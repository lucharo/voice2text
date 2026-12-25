import Foundation
import ServiceManagement

/// One command executed while setting up the Python engine from inside the menu app.
struct EngineInstallStep: Equatable {
    let label: String
    let executable: String
    let arguments: [String]
    let extraEnv: [String: String]
}

/// Finds `uv` and installs the `voice2text` tool on Python 3.13 without requiring Terminal.
enum EngineInstaller {
    static let uvInstallerURL = "https://astral.sh/uv/install.sh"

    /// Search PATH plus the standard uv and Homebrew locations (the GUI app's PATH is short).
    static func findUV(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let pathDirs = (environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        let extra = [
            home + "/.local/bin",
            home + "/.cargo/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        var seen = Set<String>()
        for dir in pathDirs + extra where seen.insert(dir).inserted {
            let candidate = (dir as NSString).appendingPathComponent("uv")
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    /// Commands needed to install `voice2text` on Python 3.13, installing `uv` into
    /// `~/.local/bin` first when it is absent (without touching the user's shell rc files).
    static func steps(uvPath: String?, home: String = NSHomeDirectory()) -> [EngineInstallStep] {
        let uvDir = home + "/.local/bin"
        let resolvedUV = uvPath ?? (uvDir + "/uv")
        var result: [EngineInstallStep] = []
        if uvPath == nil {
            result.append(EngineInstallStep(
                label: "Installing uv…",
                executable: "/bin/sh",
                arguments: ["-c", "/usr/bin/curl -LsSf \(uvInstallerURL) | /bin/sh"],
                extraEnv: ["UV_NO_MODIFY_PATH": "1", "UV_INSTALL_DIR": uvDir]
            ))
        }
        result.append(EngineInstallStep(
            label: "Installing voice2text engine (Python 3.13)…",
            executable: resolvedUV,
            arguments: ["tool", "install", "--upgrade", "--python", "3.13", "--compile-bytecode", "voice2text"],
            extraEnv: ["UV_SYSTEM_CERTS": "true", "UV_NATIVE_TLS": "true"]
        ))
        return result
    }

    /// Runs the install steps on a background queue, appending output to `logPath`.
    static func run(
        home: String = NSHomeDirectory(),
        logPath: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onProgress: @escaping (String) -> Void,
        onComplete: @escaping (String?) -> Void
    ) {
        let uvPath = findUV(environment: environment, home: home)
        let plan = steps(uvPath: uvPath, home: home)
        let logDir = (logPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)

        DispatchQueue.global(qos: .userInitiated).async {
            var failed: String?
            for step in plan where failed == nil {
                DispatchQueue.main.async { onProgress(step.label) }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: step.executable)
                process.arguments = step.arguments
                var env = environment
                let inherited = env["PATH"] ?? "/usr/bin:/bin"
                env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(inherited)"
                for (k, v) in step.extraEnv { env[k] = v }
                process.environment = env
                process.standardInput = FileHandle.nullDevice
                let fd = open(logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
                if fd >= 0 {
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    process.standardOutput = handle
                    process.standardError = handle
                }
                do {
                    try process.run()
                    process.waitUntilExit()
                    if process.terminationStatus != 0 {
                        failed = "\(step.label) failed (exit \(process.terminationStatus)); see Log."
                    }
                } catch {
                    failed = "\(step.label) failed: \(error.localizedDescription)"
                }
            }
            DispatchQueue.main.async { onComplete(failed) }
        }
    }
}

/// Whether the update's engine step did what was asked. uv exits 0 with "Nothing to upgrade" when the engine was
/// installed at one version (`voice2text==0.8.2`), so its word is not enough.
enum EngineUpdate {
    static let command = "uv tool install --upgrade --python 3.13 --compile-bytecode voice2text"

    /// The step that updates the engine, not brew's or the app's own.
    static func isEngine(_ step: [String]) -> Bool { step.contains("tool") && step.contains { $0.hasPrefix("voice2text") } }

    /// What is wrong when the engine now says it is `version` (nil: it did not answer) and `wanted` was asked for.
    static func problem(version: String?, wanted: String) -> String? {
        guard let version else { return "the new engine does not answer. In Terminal, run: \(command)" }
        guard version.compare(wanted, options: .numeric) == .orderedAscending else { return nil }
        return "the engine is still \(version), not \(wanted). In Terminal, run: \(command)"
    }
}

/// Manages "Start at login" through macOS Login Items (`SMAppService.mainApp`),
/// migrating or clearing any legacy LaunchAgent written by `v2t service install`.
enum LoginItem {
    static func legacyAgentURL(
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.lucharo.voice2text",
        home: String = NSHomeDirectory()
    ) -> URL {
        URL(fileURLWithPath: home + "/Library/LaunchAgents/" + bundleID + ".plist")
    }

    static func isEnabled(
        smStatus: SMAppService.Status = SMAppService.mainApp.status,
        legacyAgentExists: Bool? = nil
    ) -> Bool {
        let legacy = legacyAgentExists ?? FileManager.default.fileExists(atPath: legacyAgentURL().path)
        return smStatus == .enabled || legacy
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool, log: (String) -> Void) -> Bool {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.lucharo.voice2text"
        let legacy = legacyAgentURL(bundleID: bundleID)
        if enabled {
            do {
                try SMAppService.mainApp.register()
                log("start at login enabled (status: \(SMAppService.mainApp.status.rawValue))")
                // Migrate off any older LaunchAgent so macOS does not launch two copies.
                removeLegacyAgent(url: legacy, bundleID: bundleID)
            } catch {
                log("start at login register failed: \(error.localizedDescription)")
            }
        } else {
            if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                do {
                    try SMAppService.mainApp.unregister()
                    log("start at login disabled")
                } catch {
                    log("start at login unregister failed: \(error.localizedDescription)")
                }
            }
            removeLegacyAgent(url: legacy, bundleID: bundleID)
        }
        return isEnabled()
    }

    /// Parses the active `pid = <n>` line from `launchctl print gui/<uid>/<label>` output.
    static func parseLaunchctlPID(_ output: String) -> pid_t? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.components(separatedBy: " = ")
            if parts.count == 2, parts[0] == "pid", let pid = pid_t(parts[1]) {
                return pid
            }
        }
        return nil
    }

    /// Never synchronously bootout the launchd job that owns this running process: doing so
    /// terminates the app mid-toggle. Only bootout when `launchctl print` confirmed the job is
    /// loaded and does not own this PID. Because `v2t service`'s plist sets `RunAtLoad` without
    /// `KeepAlive`, deleting the plist file alone stops it from starting at future logins.
    static func shouldBootoutLegacyAgent(loaded: Bool, jobPID: pid_t?, currentPID: pid_t = getpid()) -> Bool {
        loaded && jobPID != currentPID
    }

    private static func legacyAgentStatus(bundleID: String) -> (loaded: Bool, pid: pid_t?) {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        probe.arguments = ["print", "gui/\(getuid())/\(bundleID)"]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        do {
            try probe.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            guard probe.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8)
            else { return (false, nil) }
            return (true, parseLaunchctlPID(text))
        } catch {
            return (false, nil)
        }
    }

    private static func removeLegacyAgent(url: URL, bundleID: String) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        // Remove the plist first so the next login cannot start it even if bootout is skipped.
        try? FileManager.default.removeItem(at: url)
        let status = legacyAgentStatus(bundleID: bundleID)
        guard shouldBootoutLegacyAgent(loaded: status.loaded, jobPID: status.pid) else { return }
        let bootout = Process()
        bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootout.arguments = ["bootout", "gui/\(getuid())/\(bundleID)"]
        bootout.standardOutput = FileHandle.nullDevice
        bootout.standardError = FileHandle.nullDevice
        try? bootout.run()
        bootout.waitUntilExit()
    }
}
