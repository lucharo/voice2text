import Foundation
import ServiceManagement

private func check(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct EngineInstallTests {
    static func main() {
        // 1. findUV prefers PATH over extra directories, and falls back to ~/.local/bin and Homebrew.
        let foundInPath = EngineInstaller.findUV(
            environment: ["PATH": "/custom/bin:/usr/bin"],
            home: "/Users/test",
            isExecutable: { $0 == "/custom/bin/uv" || $0 == "/opt/homebrew/bin/uv" }
        )
        check(foundInPath == "/custom/bin/uv", "PATH should win over Homebrew (got \(String(describing: foundInPath)))")

        let foundInLocal = EngineInstaller.findUV(
            environment: ["PATH": "/usr/bin:/bin"],
            home: "/Users/test",
            isExecutable: { $0 == "/Users/test/.local/bin/uv" }
        )
        check(foundInLocal == "/Users/test/.local/bin/uv", "should fall back to ~/.local/bin/uv")

        let foundInBrew = EngineInstaller.findUV(
            environment: ["PATH": "/usr/bin:/bin"],
            home: "/Users/test",
            isExecutable: { $0 == "/opt/homebrew/bin/uv" }
        )
        check(foundInBrew == "/opt/homebrew/bin/uv", "should fall back to /opt/homebrew/bin/uv")

        let missing = EngineInstaller.findUV(
            environment: ["PATH": "/usr/bin:/bin"],
            home: "/Users/test",
            isExecutable: { _ in false }
        )
        check(missing == nil, "should return nil when uv is absent")

        // 2. steps(uvPath:) skips uv installer when present, includes Astral installer when nil.
        let directSteps = EngineInstaller.steps(uvPath: "/opt/homebrew/bin/uv", home: "/Users/test")
        check(directSteps.count == 1, "expected 1 step when uv exists, got \(directSteps.count)")
        check(directSteps[0].executable == "/opt/homebrew/bin/uv", "should invoke found uv")
        check(directSteps[0].arguments == ["tool", "install", "--upgrade", "--python", "3.13", "--compile-bytecode", "voice2text"],
              "unexpected uv arguments: \(directSteps[0].arguments)")
        check(directSteps[0].extraEnv["UV_SYSTEM_CERTS"] == "true" && directSteps[0].extraEnv["UV_NATIVE_TLS"] == "true",
              "engine install must use macOS system certificates for corporate TLS proxies")

        let bootstrapSteps = EngineInstaller.steps(uvPath: nil, home: "/Users/test")
        check(bootstrapSteps.count == 2, "expected 2 steps when uv is absent, got \(bootstrapSteps.count)")
        check(bootstrapSteps[0].executable == "/bin/sh", "step 1 should run /bin/sh")
        check(bootstrapSteps[0].extraEnv["UV_NO_MODIFY_PATH"] == "1", "GUI install must not edit user shell rc files")
        check(bootstrapSteps[0].extraEnv["UV_INSTALL_DIR"] == "/Users/test/.local/bin", "uv should install to ~/.local/bin")
        check(bootstrapSteps[1].executable == "/Users/test/.local/bin/uv", "step 2 should run freshly installed uv")

        // An update is done only once the engine itself says so: uv exits 0 when it moved nothing.
        check(EngineUpdate.problem(version: "0.8.2", wanted: "0.9.0") ==
              "the engine is still 0.8.2, not 0.9.0. In Terminal, run: uv tool install --upgrade --python 3.13 --compile-bytecode voice2text",
              "an engine that stayed old is a failed update")
        check(EngineUpdate.problem(version: nil, wanted: "0.9.0") != nil, "an engine that does not answer is a failed update")
        check(["0.9.0", "0.10.0"].allSatisfy { EngineUpdate.problem(version: $0, wanted: "0.9.0") == nil },
              "the version asked for, or one after it, is a finished update")
        let steps = [
            ["/usr/bin/env", "UV_TOOL_DIR=/t", "/bin/uv", "tool", "upgrade", "--compile-bytecode", "voice2text"],
            ["/usr/bin/env", "UV_TOOL_DIR=/t", "/bin/uv", "tool", "install", "--upgrade", "voice2text[qwen]"],
            ["/opt/homebrew/bin/brew", "upgrade", "--cask", "voice2text"],
            ["/t/voice2text/bin/python", "-m", "v2t", "update", "--stage-app", "0.9.0"],
        ]
        check(steps.map(EngineUpdate.isEngine) == [true, true, false, false], "only uv's step changes the engine")

        // 3. LoginItem.isEnabled honours either SMAppService.enabled or a legacy LaunchAgent plist.
        check(!LoginItem.isEnabled(smStatus: .notRegistered, legacyAgentExists: false), "off when neither enabled")
        check(LoginItem.isEnabled(smStatus: .enabled, legacyAgentExists: false), "on when SMAppService enabled")
        check(LoginItem.isEnabled(smStatus: .notRegistered, legacyAgentExists: true), "on when legacy LaunchAgent exists")
        check(LoginItem.isEnabled(smStatus: .enabled, legacyAgentExists: true), "on when both exist")

        let url = LoginItem.legacyAgentURL(bundleID: "com.lucharo.voice2text", home: "/Users/test")
        check(url.path == "/Users/test/Library/LaunchAgents/com.lucharo.voice2text.plist", "unexpected legacy URL: \(url.path)")

        // 4. Never bootout the legacy LaunchAgent if it owns the currently running process or is unloaded.
        check(LoginItem.parseLaunchctlPID("state = running\n\tpid = 4242\n") == 4242, "should parse pid line")
        check(LoginItem.parseLaunchctlPID("state = not running\n") == nil, "should return nil when no pid line")
        check(!LoginItem.shouldBootoutLegacyAgent(loaded: true, jobPID: 4242, currentPID: 4242), "must not bootout own process")
        check(!LoginItem.shouldBootoutLegacyAgent(loaded: false, jobPID: nil, currentPID: 4242), "skip bootout when not loaded")
        check(LoginItem.shouldBootoutLegacyAgent(loaded: true, jobPID: 9999, currentPID: 4242), "may bootout a different pid")
        check(LoginItem.shouldBootoutLegacyAgent(loaded: true, jobPID: nil, currentPID: 4242), "may bootout an idle loaded registration")

        // 5. The app runs Python's engine until its menu switches to the Swift one it was built with.
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-engine-\(getpid()).app")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let program = bundle.appendingPathComponent("Contents/MacOS/v2t")
        try! FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        check(EngineProgram.held(in: bundle) == nil, "an app built without the Swift engine holds none")
        FileManager.default.createFile(atPath: program.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        let held = EngineProgram.held(in: bundle), python = EngineProgram(path: "/tool/python", prefix: ["-m", "v2t"])
        check(held == EngineProgram(path: program.path, prefix: []), "the engine in the app takes the command alone")

        let defaults = UserDefaults(suiteName: "v2t-engine-program-tests")!
        defaults.removePersistentDomain(forName: "v2t-engine-program-tests")
        defer { defaults.removePersistentDomain(forName: "v2t-engine-program-tests") }
        check(EngineProgram.chosen(python: "/tool/python", held: held, defaults: defaults) == python, "Python's until switched")
        check(EngineProgram.chosen(python: nil, held: held, defaults: defaults) == nil, "the switch is never on by itself")
        EngineProgram.useSwift(true, defaults: defaults)
        check(EngineProgram.chosen(python: "/tool/python", held: held, defaults: defaults) == held, "Swift's once switched")
        check(EngineProgram.chosen(python: "/tool/python", held: nil, defaults: defaults) == python, "Python's in an app without the other")
        EngineProgram.useSwift(false, defaults: defaults)
        check(EngineProgram.chosen(python: "/tool/python", held: held, defaults: defaults) == python, "and back")

        // 6. After an update the app opens again once the old one has gone, also when macOS refuses at first.
        let opened = bundle.appendingPathComponent("opened").path, open = bundle.appendingPathComponent("open").path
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
        let marker = bundle.appendingPathComponent("running").path
        let ask = "kill -0 \(old.processIdentifier) 2>/dev/null && touch '\(marker)'; true"
        _ = reopen(["/bin/sh", "-c", ask], refusals: 0, waitingFor: old.processIdentifier)
        check(!FileManager.default.fileExists(atPath: marker), "nothing runs before the old app has gone")

        // 7. An update that ends while a dictation is recorded waits for it.
        var asked = 0, relaunches: [Int] = []
        Relaunch.afterRecording({ asked += 1; return asked < 4 }, every: 0.01) { relaunches.append(asked) }
        check(relaunches == [], "not while it records")
        let end = Date() + 10
        while relaunches.isEmpty, Date() < end { RunLoop.main.run(until: Date() + 0.02) }
        RunLoop.main.run(until: Date() + 0.05)
        check(relaunches == [4], "once, as soon as it is over")
        Relaunch.afterRecording({ false }) { relaunches.append(0) }
        check(relaunches == [4, 0], "at once when nothing is recorded")

        print("EngineInstallTests: all passed")
    }
}
