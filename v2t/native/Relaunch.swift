import Foundation

/// The shell that opens the app again once this one has gone. For a moment after an app quits macOS can still count it as
/// running and refuse to open it ("_LSOpenURLsWithCompletionHandler() failed with error -600"), so a refusal is tried again.
enum Relaunch {
    static func arguments(waitingFor pid: pid_t, app: String, command: [String], open: String = "/usr/bin/open") -> [String] {
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.5; done
        app=$2 open=$3; shift 3
        "$@" && exit
        for i in $(seq 30); do sleep 1; "$open" "$app" && exit; done
        echo "could not reopen Voice2Text; open it from Applications"
        """
        return ["/bin/sh", "-c", script, "sh", String(pid), app, open] + command
    }

    /// Does `work` once nothing is being recorded: quitting drops a recording, and an update ends when it likes.
    static func afterRecording(_ isRecording: @escaping () -> Bool, every interval: TimeInterval = 0.5, do work: @escaping () -> Void) {
        guard isRecording() else { return work() }
        let timer = Timer(timeInterval: interval, repeats: true) { timer in
            guard !isRecording() else { return }
            timer.invalidate()
            work()
        }
        RunLoop.main.add(timer, forMode: .common)  // with the menu open too
    }
}
