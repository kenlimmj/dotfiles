import AppKit
import Foundation
import Quartz

// Popup-safe focus-follows-mouse daemon + display geometry helper for AeroSpace.
// Build: swiftc -O aerospace-ffm.swift -o ~/.local/bin/aerospace-ffm

let aerospaceBin = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/aerospace")
    ? "/opt/homebrew/bin/aerospace"
    : "/usr/local/bin/aerospace"
let lockPath = "/tmp/aerospace-ffm.lock"
let dwellSeconds: TimeInterval = 0.11
let tickInterval: TimeInterval = 0.06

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

final class FocusFollowsMouse {
    private var lastPos: NSPoint = NSEvent.mouseLocation
    private var lastMoveTime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var pendingCheck: Bool = false
    private var lastAttemptedWid: Int = -1
    private var lastAttemptTime: TimeInterval = 0

    func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let pos = NSEvent.mouseLocation

        if abs(pos.x - lastPos.x) > 0.5 || abs(pos.y - lastPos.y) > 0.5 {
            lastPos = pos
            lastMoveTime = now
            pendingCheck = true
            return
        }

        guard pendingCheck else { return }
        guard (now - lastMoveTime) >= dwellSeconds else { return }
        pendingCheck = false

        // Guard 1: Don't interfere during clicks/drags or while holding modifier keys.
        if NSEvent.pressedMouseButtons != 0 { return }
        let mods = NSEvent.modifierFlags.intersection([.command, .option, .control, .shift])
        if !mods.isEmpty { return }

        // Guard 2: Ignore menu bar area.
        if isInMenuBar(pos) { return }

        let qPos = quartzPoint(from: pos)
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        var topLayer0Wid: Int?
        var topLayer0PID: pid_t = -1

        // Walk front-to-back in z-order.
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

            // Ignore static menu bar items (Control Center / status items at top strip).
            if layer >= 24 && rect.height <= 38.0 { continue }

            // Guard 3: If any popup, menu, popover, dropdown, sheet, or panel (layer > 0)
            // is under the cursor OR currently open for the frontmost app, stay hands-off!
            if layer > 0 {
                if rect.contains(qPos) { return }
                if pid == frontPID && rect.width >= 30 && rect.height >= 30 { return }
                continue
            }

            // Ignore tiny invisible helper windows at layer 0.
            if rect.width < 50.0 || rect.height < 50.0 { continue }

            if rect.contains(qPos) {
                topLayer0Wid = wid
                topLayer0PID = pid
                break
            }
        }

        guard let targetWid = topLayer0Wid else { return }

        // Avoid repeating the same focus call back-to-back within 1s.
        if targetWid == lastAttemptedWid && (now - lastAttemptTime) < 1.0 {
            return
        }

        // Guard 4: Verify targetWid is a managed AeroSpace window (not an unmanaged
        // layer-0 Chrome extension popup / dialog / sheet) and isn't already focused.
        guard let focusedOut = runAero(["list-windows", "--focused", "--format", "%{window-id}"]) else {
            return
        }
        let focusedWid = Int(focusedOut.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        if targetWid == focusedWid { return }

        guard let allOut = runAero(["list-windows", "--monitor", "all", "--format", "%{window-id}"]) else {
            return
        }
        let managedWids = Set(allOut.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
        guard managedWids.contains(targetWid) else {
            // Unmanaged layer-0 window (e.g., extension popup or sheet) -> do nothing!
            return
        }

        // If the frontmost app owns an unmanaged layer-0 popup right above another window,
        // our front-to-back loop already caught it above. Safe to focus targetWid!
        _ = topLayer0PID
        lastAttemptedWid = targetWid
        lastAttemptTime = now
        _ = runAero(["focus", "--window-id", String(targetWid)])
    }
}

if CommandLine.arguments.contains("--displays") {
    printDisplaysJSON()
    exit(0)
}

guard let lockFd = acquireLock() else {
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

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
