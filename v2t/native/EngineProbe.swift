import Foundation

/// Shared by the updater and the menu app. A valid signature alone doesn't tell us
/// whether this Mac will let the signed engine start (issue #487).
enum EngineProbe {
    static let advice = "The new v2t did not confirm its version in 15 seconds. Try again or ask IT to allow Voice2Text and v2t (Team ID 7V3HZUL435). https://v2t.luischav.es/faq/#managed-mac"

    static func answers(in app: URL, version: String) -> Bool {
        let process = Process(), reply = Pipe(), done = DispatchSemaphore(value: 0)
        // Start the timer outside the exec that may stall. The shell becomes the engine, keeping its PID.
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"exec "$1" --version"#, "sh", app.appendingPathComponent("Contents/MacOS/v2t").path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = reply
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return false }
        // Homebrew's app launch allowance: Library/Homebrew/cask/ci/zap_check.rb, LAUNCH_TIMEOUT.
        if done.wait(timeout: .now() + 15) == .timedOut {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            return false
        }
        return process.terminationStatus == 0 && reply.fileHandleForReading.readDataToEndOfFile() == Data("v2t \(version)\n".utf8)
    }
}
