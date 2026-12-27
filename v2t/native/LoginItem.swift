import Foundation
import ServiceManagement

/// Manages "Start at login" through macOS Login Items (`SMAppService.mainApp`),
/// migrating or clearing any legacy LaunchAgent written by `v2t service install`.
enum LoginItem {
    static let approval = "Approve Voice2Text in System Settings > General > Login Items."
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
