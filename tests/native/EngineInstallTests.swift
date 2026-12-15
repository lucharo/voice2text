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

        print("EngineInstallTests: all passed")
    }
}
