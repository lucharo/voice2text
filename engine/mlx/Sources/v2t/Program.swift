import ApplicationServices
import ArgumentParser
import AVFoundation
import V2TCommands
import V2TDictation
import V2TMac
import V2TStore

/// `v2t`: the commands, and the engine when given none.
@main enum Program {
  /// The app's, when it is in the app.
  static let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"

  static func main() {
    startInItsApp()
    if CommandLine.arguments.count == 1 {
      for number in [SIGHUP, SIGUSR1, SIGUSR2] { signal(number, SIG_IGN) }  // until the engine hears them
    }
    Task.detached(priority: .userInitiated) {
      var console = Console()
      (console.version, console.models) = (version, { Shelf(in: $0) })
      await Console.$current.withValue(console) { await Root.main() }
      exit(0)
    }
    CFRunLoopRun()  // macOS tells only a main thread that does this which app is in front
  }

  /// Started through a link (Homebrew's, or the app's in ~/.local/bin) a program does not find the app it is in, whose
  /// resources and version it needs: so it starts again by its own path.
  private static func startInItsApp() {
    guard let link = Bundle.main.executableURL, (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil else { return }
    let own = link.resolvingSymlinksInPath().path
    var arguments = [strdup(own)] + CommandLine.arguments.dropFirst().map { strdup($0) } + [nil]
    execv(own, &arguments)
  }

  private struct Root: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "v2t", abstract: "Dictation on this Mac: hold the hotkey, speak, let go.",
      discussion: "Without a command it listens for the hotkey until it is stopped, as the Voice2Text app has it do.",
      version: "v2t \(version)", subcommands: Commands.all)

    func run() async throws { throw ExitCode(await runEngine(in: StoreFolder())) }
  }

  /// The engine speaks the protocol of Python's: `run/status.json`, the lock, `run/last-error` and the signals.
  private static func runEngine(in folder: StoreFolder) async -> Int32 {
    do {
      guard let lock = try RunLock(in: folder) else {
        log("v2t already running. Stop it first: v2t stop")
        return 1
      }
      folder.remember(problem: "")
      log("v2t \(version) starting (pid \(getpid()), \(CommandLine.arguments[0]))")
      setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT)
      let activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Voice2Text push-to-talk engine")
      defer { ProcessInfo.processInfo.endActivity(activity) }
      if ProcessInfo.processInfo.environment["V2T_LAUNCH_CONTEXT"] != "menubar" { await askForPermissions() }

      let engine = try Engine(
        in: folder, version: version, models: Shelf(in: folder), microphone: Microphone(), ownMicrophone: Microphone(own: true),
        desktop: MacDesktop(in: folder)
      ) { KeyListener(hotkey: $0, isPaused: $1, send: $2) }
      let end = try await engine.run()
      return withExtendedLifetime(lock) { end == .restart ? restart() : 0 }
    } catch {
      log("v2t stopped with an error: \(error)")
      folder.remember(problem: "v2t stopped with an error: \(error)")
      return 1
    }
  }

  /// The Mac app asks for them itself.
  private static func askForPermissions() async {
    _ = await AVCaptureDevice.requestAccess(for: .audio)
    AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
  }

  /// The program again, perhaps a newer one, in this process. Its lock goes with the exec, and the new one takes it.
  private static func restart() -> Int32 {
    log("Restarting v2t")
    let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
    var arguments = CommandLine.arguments.map { strdup($0) } + [nil]
    execv(path, &arguments)
    log("v2t could not restart (\(String(cString: strerror(errno))))")
    return 1
  }
}
