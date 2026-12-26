import AppKit
import ServiceManagement

/// The app's executable, called by `v2t service` without starting another menu or taking its lock.
@MainActor enum AppService {
    static let startRequest = Notification.Name("com.lucharo.voice2text.start")

    static func run(_ action: String, home: URL) -> Int32 {
        func fail(_ reason: String) -> Int32 {
            FileHandle.standardError.write(Data((reason + "\n").utf8))
            return 1
        }
        func menu() -> NSRunningApplication? {
            guard let id = Bundle.main.bundleIdentifier else { return nil }
            return NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
                $0.processIdentifier != getpid() && !$0.isTerminated &&
                    $0.bundleURL?.resolvingSymlinksInPath().path == Bundle.main.bundleURL.resolvingSymlinksInPath().path
            }
        }
        func engineParent() -> pid_t? {
            let lock = home.appendingPathComponent("run/v2t.lock")
            guard let pid = ExternalEngineProbe.lockHolderPID(lockURL: lock) else { return nil }
            return ExternalEngineProbe.liveInspect(pid: pid)?.ppid
        }
        // As in 0.9.1, allow two minutes for a start or for the last dictation to finish on quit.
        func wait(until done: () -> Bool) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 120
            while !done() {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
            }
            return true
        }

        switch action {
        case "install", "uninstall":
            let enable = action == "install"
            var detail = ""
            let enabled = LoginItem.setEnabled(enable) { detail = $0 }
            if SMAppService.mainApp.status == .requiresApproval { return fail(LoginItem.approval) }
            guard enabled == enable, !enable || SMAppService.mainApp.status == .enabled else {
                return fail("Could not change Start at Login. \(detail)")
            }
            print("Start at Login: \(enabled ? "on" : "off")")
        case "status":
            let app = menu(), parent = engineParent()
            if let app {
                if let parent {
                    print(parent == app.processIdentifier ? "running" : "menu running; v2t is running outside the login service")
                } else { print("menu running; v2t off") }
            } else if parent != nil { print("v2t is running outside the login service") }
            else { print("not running") }
            if SMAppService.mainApp.status == .requiresApproval { return fail(LoginItem.approval) }
            print("Start at Login: \(LoginItem.isEnabled() ? "on" : "off")")
        case "start":
            let app = menu()
            if let parent = engineParent(), parent != app?.processIdentifier {
                return fail("v2t is running outside the login service. Stop it first with `v2t stop`.")
            }
            if let app {
                // `open --args` cannot give arguments to a copy that's already open.
                DistributedNotificationCenter.default().postNotificationName(
                    startRequest, object: String(app.processIdentifier), userInfo: nil, deliverImmediately: true
                )
            } else {
                let open = Process()
                open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                open.arguments = ["-n", Bundle.main.bundlePath, "--args", "--start"]
                do { try open.run() } catch { return fail(error.localizedDescription) }
                open.waitUntilExit()
                guard open.terminationStatus == 0 else { return fail("Could not open Voice2Text.") }
            }
            guard wait(until: { if let parent = engineParent() { return parent == menu()?.processIdentifier }; return false }) else {
                return fail("The engine did not start. Check Voice2Text for a permission request or error.")
            }
            print("started")
        case "stop":
            guard let app = menu() else { print("not running"); return 0 }
            // The menu's normal quit path waits for its own engine. Never stop a Terminal engine.
            guard app.terminate(), wait(until: { app.isTerminated }) else { return fail("Voice2Text did not quit.") }
            print("stopped")
        default: return fail("Unknown service action: \(action)")
        }
        return 0
    }
}
