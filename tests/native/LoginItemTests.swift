import Foundation
import ServiceManagement

private func check(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct LoginItemTests {
    static func main() {
        // 1. LoginItem.isEnabled honours either SMAppService.enabled or a legacy LaunchAgent plist.
        check(!LoginItem.isEnabled(smStatus: .notRegistered, legacyAgentExists: false), "off when neither enabled")
        check(LoginItem.isEnabled(smStatus: .enabled, legacyAgentExists: false), "on when SMAppService enabled")
        check(LoginItem.isEnabled(smStatus: .notRegistered, legacyAgentExists: true), "on when legacy LaunchAgent exists")
        check(LoginItem.isEnabled(smStatus: .enabled, legacyAgentExists: true), "on when both exist")

        let url = LoginItem.legacyAgentURL(bundleID: "com.lucharo.voice2text", home: "/Users/test")
        check(url.path == "/Users/test/Library/LaunchAgents/com.lucharo.voice2text.plist", "unexpected legacy URL: \(url.path)")

        // 2. Never bootout the legacy LaunchAgent if it owns the currently running process or is unloaded.
        check(LoginItem.parseLaunchctlPID("state = running\n\tpid = 4242\n") == 4242, "should parse pid line")
        check(LoginItem.parseLaunchctlPID("state = not running\n") == nil, "should return nil when no pid line")
        check(!LoginItem.shouldBootoutLegacyAgent(loaded: true, jobPID: 4242, currentPID: 4242), "must not bootout own process")
        check(!LoginItem.shouldBootoutLegacyAgent(loaded: false, jobPID: nil, currentPID: 4242), "skip bootout when not loaded")
        check(LoginItem.shouldBootoutLegacyAgent(loaded: true, jobPID: 9999, currentPID: 4242), "may bootout a different pid")
        check(LoginItem.shouldBootoutLegacyAgent(loaded: true, jobPID: nil, currentPID: 4242), "may bootout an idle loaded registration")

        // 3. After an update the app opens again once the old one has gone, also when macOS refuses at first.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-relaunch-\(getpid())")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let opened = folder.appendingPathComponent("opened").path, open = folder.appendingPathComponent("open").path
        func reopen(_ command: [String], refusals: Int, waitingFor pid: pid_t = 0) -> [String] {
            try? FileManager.default.removeItem(atPath: opened)
            let script = "#!/bin/sh\necho \"$1\" >> '\(opened)'\n[ $(wc -l < '\(opened)') -gt \(refusals) ]\n"
            FileManager.default.createFile(atPath: open, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
            let gone = pid == 0 ? pid_t(Int32.max) : pid  // no process has the highest number
            let arguments = Relaunch.arguments(waitingFor: gone, app: "/A b.app", command: command, open: open)
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: arguments[0])
            shell.arguments = Array(arguments.dropFirst())
            try! shell.run()
            shell.waitUntilExit()
            return ((try? String(contentsOfFile: opened, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        check(reopen([open, "/A b.app"], refusals: 0) == ["/A b.app"], "opened once when macOS agrees")
        check(reopen([open, "/A b.app"], refusals: 2) == Array(repeating: "/A b.app", count: 3), "asked again until macOS agrees")
        check(reopen(["/usr/bin/false"], refusals: 0) == ["/A b.app"], "a failed swap still opens the app")
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["1"]
        try! old.run()
        let marker = folder.appendingPathComponent("running").path
        let ask = "kill -0 \(old.processIdentifier) 2>/dev/null && touch '\(marker)'; true"
        _ = reopen(["/bin/sh", "-c", ask], refusals: 0, waitingFor: old.processIdentifier)
        check(!FileManager.default.fileExists(atPath: marker), "nothing runs before the old app has gone")

        // 4. An update that ends while a dictation is recorded waits for it.
        var asked = 0, relaunches: [Int] = []
        Relaunch.afterRecording({ asked += 1; return asked < 4 }, every: 0.01) { relaunches.append(asked) }
        check(relaunches == [], "not while it records")
        let end = Date() + 10
        while relaunches.isEmpty, Date() < end { RunLoop.main.run(until: Date() + 0.02) }
        RunLoop.main.run(until: Date() + 0.05)
        check(relaunches == [4], "once, as soon as it is over")
        Relaunch.afterRecording({ false }) { relaunches.append(0) }
        check(relaunches == [4, 0], "at once when nothing is recorded")

        // 5. `v2t` in Terminal is the app's, unless there is one already.
        let files = FileManager.default, home = folder.appendingPathComponent("home"), command = home.appendingPathComponent(".local/bin/v2t").path
        func engine(in place: String) -> URL {
            let engine = home.appendingPathComponent("\(place)/Voice2Text.app/Contents/MacOS/v2t")
            try! files.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
            files.createFile(atPath: engine.path, contents: Data(), attributes: [.posixPermissions: 0o755])
            return engine
        }
        func link(_ engine: URL, others: [String] = []) -> String? {
            try! TerminalCommand.link(to: engine, home: home, others: others)
            return try? files.destinationOfSymbolicLink(atPath: command)
        }
        let its = engine(in: "Applications"), brew = home.appendingPathComponent("brew").path
        check(link(engine(in: "Downloads")) == nil, "not for an app that is not in Applications")
        try! files.createDirectory(atPath: brew, withIntermediateDirectories: true)
        files.createFile(atPath: brew + "/v2t", contents: nil)
        check(link(its, others: [brew]) == nil, "not beside Homebrew's")
        check(link(its) == its.path, "linked where there is none")
        try! files.removeItem(atPath: command)
        try! files.createSymbolicLink(atPath: command, withDestinationPath: "/gone/v2t")
        check(link(its) == its.path, "a link to an app that has gone is replaced")
        try! files.removeItem(atPath: command)
        files.createFile(atPath: command, contents: Data("uv's".utf8))
        check(link(its) == nil && files.contents(atPath: command) == Data("uv's".utf8), "someone's own stays")
        let tool = home.appendingPathComponent("tools/voice2text"), package = tool.appendingPathComponent("lib/python3.13/site-packages/v2t")
        let uvs = tool.appendingPathComponent("bin/v2t").path
        try! files.createDirectory(atPath: tool.path + "/bin", withIntermediateDirectories: true)
        try! files.createDirectory(at: package, withIntermediateDirectories: true)
        files.createFile(atPath: uvs, contents: nil, attributes: [.posixPermissions: 0o755])
        try! files.removeItem(atPath: command)
        try! files.createSymbolicLink(atPath: command, withDestinationPath: uvs)
        check(link(its) == uvs, "uv's with the compiled engine stays")
        files.createFile(atPath: package.path + "/app.py", contents: nil)
        check(link(its, others: [brew]) == uvs, "Homebrew's is enough beside uv's old one")
        check(link(its) == its.path, "uv's with the engine in Python is replaced")

        print("LoginItemTests: all passed")
    }
}
