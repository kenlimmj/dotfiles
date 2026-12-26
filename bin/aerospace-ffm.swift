import AppKit
import Foundation
import Quartz

// Popup-safe window-entry focus-follows-mouse daemon + display geometry helper for AeroSpace.
// Build: swiftc -O aerospace-ffm.swift -o ~/.local/bin/aerospace-ffm

let aerospaceBin = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/aerospace")
    ? "/opt/homebrew/bin/aerospace"
    : "/usr/local/bin/aerospace"
let lockPath = "/tmp/aerospace-ffm.lock"
let logPath = (NSHomeDirectory() as NSString).appendingPathComponent(".local/state/aerospace/events.jsonl")
let tickInterval: TimeInterval = 0.02       // 20ms poll (idle = 0 syscalls)
let quickExitWindowSec: TimeInterval = 0.30 // leaving an FFM-focused window in <300ms => likely pass-through overshoot

func parseEntryDelayMs() -> Int {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: "--entry-ms"), idx + 1 < args.count,
       let val = Int(args[idx + 1]), val >= 0 {
        return val
    }
    return 40
}

let entryDelayMs: Int = parseEntryDelayMs()
let entryDelaySec: TimeInterval = Double(entryDelayMs) / 1000.0

func isoNow() -> String {
    let fmt = ISO8601DateFormatter()
    fmt.timeZone = TimeZone.current
    fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fmt.string(from: Date())
}

func appendEvent(_ fields: [String: Any]) {
    var payload = fields
    payload["ts"] = isoNow()
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
          var line = String(data: data, encoding: .utf8) else { return }
    line.append("\n")
    guard let lineData = line.data(using: .utf8) else { return }
    let url = URL(fileURLWithPath: logPath)
    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let fh = try? FileHandle(forWritingTo: url) {
        defer { try? fh.close() }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: lineData)
    } else {
        try? lineData.write(to: url)
    }
}

func runAero(_ args: [String]) -> String? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: aerospaceBin)
    proc.arguments = args
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    } catch {
        return nil
    }
}

func printDisplaysJSON() {
    let mainScreen = NSScreen.screens.first
    var out: [[String: Any]] = []
    for screen in NSScreen.screens {
        let f = screen.frame
        let vf = screen.visibleFrame
        out.append([
            "name": screen.localizedName,
            "width": Int(f.width),
            "height": Int(f.height),
            "visibleWidth": Int(vf.width),
            "visibleHeight": Int(vf.height),
            "x": Int(f.origin.x),
            "y": Int(f.origin.y),
            "isMain": screen == mainScreen,
        ])
    }
    if let data = try? JSONSerialization.data(withJSONObject: out, options: []),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

func quartzPoint(from appKitPoint: NSPoint) -> CGPoint {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    return CGPoint(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
}

func isInMenuBar(_ appKitPoint: NSPoint) -> Bool {
    for screen in NSScreen.screens {
        if screen.frame.contains(appKitPoint) {
            let distFromTop = screen.frame.maxY - appKitPoint.y
            return distFromTop <= 36.0
        }
    }
    return false
}

func acquireLock() -> Int32? {
    let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { return nil }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        close(fd)
        return nil
    }
    ftruncate(fd, 0)
    let pidStr = "\(getpid())\n"
    _ = pidStr.withCString { write(fd, $0, strlen($0)) }
    return fd
}

enum HitResult {
    case popupBlocked(reason: String)
    case window(wid: Int, pid: pid_t)
    case none
}

final class FocusFollowsMouse {
    private var lastPos: NSPoint = NSEvent.mouseLocation
    private var currentHoverWid: Int = -1
    private var hoverEnteredAt: TimeInterval = 0
    private var hoverProcessed: Bool = true

    private var lastFFMTargetWid: Int = -1
    private var lastFFMTime: TimeInterval = 0
    private var lastPopupLogTime: TimeInterval = 0

    private func hitTest(at appKitPos: NSPoint) -> HitResult {
        let qPos = quartzPoint(from: appKitPos)
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return .none }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1

        for win in infoList {
            let alpha = (win[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.01 { continue }

            let owner = (win[kCGWindowOwnerName as String] as? String) ?? ""
            if owner == "borders" || owner == "Window Server" || owner == "Dock" || owner == "Wallpaper" {
                continue
            }

            let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
            let pid = (win[kCGWindowOwnerPID as String] as? pid_t) ?? -1
            let wid = (win[kCGWindowNumber as String] as? Int) ?? 0
            guard let boundsDict = win[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            // Ignore static menu bar items (Control Center / status bar strip).
            if layer >= 24 && rect.height <= 38.0 { continue }

            // Popup / menu / popover / floating panel guard.
            if layer > 0 {
                if rect.contains(qPos) {
                    return .popupBlocked(reason: "layer_gt_0_under_cursor:\(owner):L\(layer)")
                }
                if pid == frontPID && rect.width >= 30 && rect.height >= 30 {
                    return .popupBlocked(reason: "front_app_popup:\(owner):L\(layer)")
                }
                continue
            }

            // Ignore tiny invisible helper windows at layer 0.
            if rect.width < 50.0 || rect.height < 50.0 { continue }

            if rect.contains(qPos) {
                return .window(wid: wid, pid: pid)
            }
        }
        return .none
    }

    func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let pos = NSEvent.mouseLocation
        let moved = abs(pos.x - lastPos.x) > 0.5 || abs(pos.y - lastPos.y) > 0.5

        // Fast idle path: cursor hasn't moved and no window-entry timer is pending.
        if !moved && hoverProcessed {
            return
        }
        if moved {
            lastPos = pos
        }

        // Guard 1: Don't interfere while clicking/dragging or holding modifier keys.
        if NSEvent.pressedMouseButtons != 0 {
            hoverProcessed = true
            return
        }
        let mods = NSEvent.modifierFlags.intersection([.command, .option, .control, .shift])
        if !mods.isEmpty {
            hoverProcessed = true
            return
        }

        // Guard 2: Ignore menu bar strip.
        if isInMenuBar(pos) {
            hoverProcessed = true
            return
        }

        switch hitTest(at: pos) {
        case .popupBlocked(let reason):
            hoverProcessed = true
            if (now - lastPopupLogTime) >= 2.0 {
                lastPopupLogTime = now
                appendEvent([
                    "_event": "ffm-popup-guard",
                    "reason": reason,
                ])
            }
            return

        case .none:
            hoverProcessed = true
            return

        case .window(let wid, _):
            if wid != currentHoverWid {
                // If we exited a previously pending window before entryDelay elapsed, log pass-through prevented.
                if !hoverProcessed && currentHoverWid > 0 {
                    let stayedMs = Int(((now - hoverEnteredAt) * 1000.0).rounded())
                    appendEvent([
                        "_event": "ffm-passthrough",
                        "skippedWindowId": currentHoverWid,
                        "stayedMs": stayedMs,
                        "entryDelayMs": entryDelayMs,
                    ])
                }
                // If we just left an FFM-focused window very quickly (<300ms), record overshoot signal for tuning!
                if currentHoverWid == lastFFMTargetWid && (now - lastFFMTime) < quickExitWindowSec {
                    let exitMs = Int(((now - lastFFMTime) * 1000.0).rounded())
                    appendEvent([
                        "_event": "ffm-quick-exit",
                        "windowId": currentHoverWid,
                        "nextWindowId": wid,
                        "exitMs": exitMs,
                        "entryDelayMs": entryDelayMs,
                    ])
                    lastFFMTargetWid = -1
                }

                currentHoverWid = wid
                hoverEnteredAt = now
                hoverProcessed = false
            }

            if hoverProcessed {
                return
            }

            let elapsed = now - hoverEnteredAt
            guard elapsed >= entryDelaySec else {
                return
            }
            hoverProcessed = true

            // Guard 3: Verify target is a managed AeroSpace window and not already focused.
            let t0 = ProcessInfo.processInfo.systemUptime
            guard let focusedOut = runAero(["list-windows", "--focused", "--format", "%{window-id}"]) else {
                return
            }
            let focusedWid = Int(focusedOut.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
            if wid == focusedWid {
                return
            }

            guard let allOut = runAero(["list-windows", "--monitor", "all", "--format", "%{window-id}"]) else {
                return
            }
            let managedWids = Set(
                allOut.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            )
            guard managedWids.contains(wid) else {
                if (now - lastPopupLogTime) >= 2.0 {
                    lastPopupLogTime = now
                    appendEvent([
                        "_event": "ffm-popup-guard",
                        "reason": "unmanaged_layer0_window:\(wid)",
                    ])
                }
                return
            }

            _ = runAero(["focus", "--window-id", String(wid)])
            let t1 = ProcessInfo.processInfo.systemUptime
            lastFFMTargetWid = wid
            lastFFMTime = t1
            appendEvent([
                "_event": "ffm-focus",
                "windowId": wid,
                "prevWindowId": focusedWid,
                "entryDelayMs": entryDelayMs,
                "actualEntryMs": Int((elapsed * 1000.0).rounded()),
                "ipcMs": Int(((t1 - t0) * 1000.0).rounded()),
            ])
        }
    }
}

if CommandLine.arguments.contains("--displays") {
    printDisplaysJSON()
    exit(0)
}

guard let lockFd = acquireLock() else {
    exit(0)
}
_ = lockFd

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

appendEvent([
    "_event": "ffm-started",
    "pid": Int(getpid()),
    "entryDelayMs": entryDelayMs,
    "tickMs": Int((tickInterval * 1000.0).rounded()),
])

let ffm = FocusFollowsMouse()
let timer = Timer(timeInterval: tickInterval, repeats: true) { _ in
    ffm.tick()
}
RunLoop.main.add(timer, forMode: .common)

signal(SIGTERM) { _ in
    exit(0)
}
signal(SIGINT) { _ in
    exit(0)
}

app.run()
