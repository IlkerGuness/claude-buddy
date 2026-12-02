import Cocoa
import ApplicationServices

// MARK: - Chat / Cowork in the Claude desktop app (experimental)
//
// Chat and Cowork don't run Claude Code hooks, so nothing tells us what they're doing.
// Instead this reads the Claude app's window through Accessibility (the same permission
// used to type commands): a visible "Stop" button means Claude is answering, an
// "Allow / Approve" button means it is waiting for you. The result is written as one more
// session file in ~/.claude/claudebar/sessions, so the rest of the app needs no changes.
//
// Turn off:   defaults write com.touchbarclaude.app disableDesktopWatcher -bool YES
// Debug dump: create an empty file ~/.claude/claudebar/ax-dump-request; within a second the
//             app lists every button it can see in ~/.claude/claudebar/ax-buttons.txt and
//             removes the request.

final class DesktopWatcher {
    static let shared = DesktopWatcher()

    private let sid = "claude-desktop-chat"
    private let queue = DispatchQueue(label: "touchbarclaude.desktopwatcher", qos: .utility)
    private var timer: Timer?
    private var busy = false
    private var primedPid: pid_t = 0

    private var state = ""          // what the session file says now ("" = no file)
    private var since = 0.0         // when that state began
    private var workStart = 0.0     // when the current answer began
    private var lastWrite = 0.0

    static var disabled: Bool { UserDefaults.standard.bool(forKey: "disableDesktopWatcher") }

    private var dumpDir: URL { StatusModel.dir.deletingLastPathComponent() }   // ~/.claude/claudebar

    func start() {
        guard !Self.disabled, timer == nil else { return }
        removeFile()      // a file left by an earlier run (quit or crash mid-answer) would stick on "working"
        timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.kick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func kick() {
        guard !busy else { return }
        busy = true
        queue.async { [weak self] in
            self?.poll()
            DispatchQueue.main.async { self?.busy = false }
        }
    }

    // MARK: Polling

    private func poll() {
        let now = Date().timeIntervalSince1970
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: CommandCatalog.desktopBundleId).first else {
            if !state.isEmpty { removeFile(); state = "" }
            return
        }
        guard AXIsProcessTrusted() else {             // no Accessibility permission (yet): show nothing
            if !state.isEmpty { removeFile(); state = "" }
            return
        }

        let dumpRequest = dumpDir.appendingPathComponent("ax-dump-request")
        let wantDump = FileManager.default.fileExists(atPath: dumpRequest.path)

        let scan = scanWindows(pid: app.processIdentifier, dump: wantDump)

        if wantDump {
            let out = dumpDir.appendingPathComponent("ax-buttons.txt")
            let header = "Claude Buddy AX dump \(Date())\nworking=\(scan.working) waiting=\(scan.waiting)\n\n"
            try? (header + scan.dump.joined(separator: "\n") + "\n").write(to: out, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: dumpRequest)
        }

        let next: String
        if scan.waiting { next = "waiting" }
        else if scan.working { next = "working" }
        else if state == "working" || state == "waiting" { next = "done" }
        else if state == "done" && now - since < StatusModel.doneHold { next = "done" }
        else { next = "idle" }

        if next != state {
            if next == "working" && state != "waiting" { workStart = now }
            since = now
            state = next
            write(now: now)
        } else if (state == "working" || state == "waiting") && now - lastWrite > 30 {
            write(now: now)       // keep "updated" fresh so a long answer isn't treated as stale
        } else if now - lastWrite > 3600 {
            write(now: now)       // keep the idle file from being cleaned up as abandoned
        }
    }

    // MARK: Reading the Claude window

    private struct Scan { var working = false; var waiting = false; var dump: [String] = [] }

    private func scanWindows(pid: pid_t, dump: Bool) -> Scan {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        if primedPid != pid {
            // Electron only builds its accessibility tree for the web content when asked to.
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            primedPid = pid
        }
        var result = Scan()
        var stack: [(AXUIElement, Int)] = children(appEl, kAXWindowsAttribute).map { ($0, 0) }
        var budget = 8000
        while budget > 0, let item = stack.popLast() {
            let (el, depth) = item
            budget -= 1
            let role = string(el, kAXRoleAttribute)
            if role == "AXButton" {
                let label = [string(el, kAXTitleAttribute), string(el, kAXDescriptionAttribute),
                             string(el, kAXHelpAttribute), string(el, "AXIdentifier")]
                    .filter { !$0.isEmpty }.joined(separator: " | ")
                let l = label.lowercased()
                if dump && !label.isEmpty { result.dump.append(label) }
                if Self.isStop(l) { result.working = true }
                if Self.isPermission(l) { result.waiting = true }
                if !dump && result.working && result.waiting { break }
            }
            if depth < 80 {
                for c in children(el, kAXChildrenAttribute) { stack.append((c, depth + 1)) }
            }
        }
        return result
    }

    static func isStop(_ l: String) -> Bool {
        l.hasPrefix("stop") || l.contains("stop response") || l.contains("stop generating")
            || l.contains("durdur")
    }

    static func isPermission(_ l: String) -> Bool {
        l.hasPrefix("allow once") || l.hasPrefix("always allow") || l.hasPrefix("allow for")
            || l.hasPrefix("approve") || l.hasPrefix("izin ver") || l.hasPrefix("onayla")
    }

    private func string(_ el: AXUIElement, _ attr: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let s = v as? String else { return "" }
        return s
    }

    private func children(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success,
              let arr = v as? [AXUIElement] else { return [] }
        return arr
    }

    // MARK: The session file

    private var fileURL: URL { StatusModel.dir.appendingPathComponent(sid) }

    private func write(now: Double) {
        try? FileManager.default.createDirectory(at: StatusModel.dir, withIntermediateDirectories: true)
        let line = "\(state) \(Int(since)) \(Int(workStart == 0 ? now : workStart)) \(Int(now)) Chat\n"
        try? line.write(to: fileURL, atomically: true, encoding: .utf8)
        lastWrite = now
    }

    private func removeFile() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
