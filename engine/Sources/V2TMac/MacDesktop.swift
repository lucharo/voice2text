import AppKit
import V2TDictation
import V2TStore

/// The Mac around a dictation: the app in front, its clipboard, notifications and the music.
public final class MacDesktop: Desktop {
  private let paster: Paster, music: Music

  public init(in folder: StoreFolder) {
    paster = Paster(.general, lock: folder.home.appendingPathComponent("run/clipboard.lock"))
    music = Music(player: Self.find("nowplaying-cli"))
  }

  public func frontApp() -> FrontApp? {
    NSWorkspace.shared.frontmostApplication.map { FrontApp(name: $0.localizedName, bundle: $0.bundleIdentifier) }
  }

  public func paste(_ text: String, isWanted: @escaping @Sendable () -> Bool) async throws {
    try await paster.paste(text, isWanted: isWanted)
  }

  /// Before the engine ends.
  public func settle() {
    music.resume()
    music.wait()
    paster.settle()
  }

  /// Through AppleScript: macOS lets only an app bundle post one itself.
  public func notify(_ title: String, _ text: String) {
    let script = "on run {title, message}\ndisplay notification message with title title\nend run"
    DispatchQueue.global().async { _ = run("/usr/bin/osascript", ["-e", script, title, text]) }
  }

  public func openMicrophoneSettings() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
  }

  public func pauseMusic() { music.pause() }
  public func resumeMusic() { music.resume() }
  public func isInCall() -> Bool { Microphone.isUsedElsewhere() }

  /// A command on the PATH, or where Homebrew puts it: an app started from the Dock has no such PATH.
  static func find(_ command: String, path: String? = ProcessInfo.processInfo.environment["PATH"]) -> String? {
    let folders = (path ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin"]
    return folders.map { "\($0)/\(command)" }.first(where: FileManager.default.isExecutableFile)
  }
}

/// Pauses what plays while the user dictates, with nowplaying-cli.
final class Music: @unchecked Sendable {  // `isPaused` is touched on `queue` only
  private let queue = DispatchQueue(label: "v2t.music"), player: String?
  private var isPaused = false

  init(player: String?) { self.player = player }

  func pause() {
    guard let player else { return }
    queue.async { [self] in
      guard run(player, ["get", "playbackRate"]) == "1" else { return }
      _ = run(player, ["pause"])
      isPaused = true
    }
  }

  func resume() {
    guard let player else { return }
    queue.async { [self] in
      if isPaused { _ = run(player, ["play"]) }
      isPaused = false
    }
  }

  func wait() { queue.sync {} }
}

/// What a command prints, once it is done.
private func run(_ command: String, _ arguments: [String]) -> String {
  let process = Process(), out = Pipe()
  process.executableURL = URL(fileURLWithPath: command)
  process.arguments = arguments
  (process.standardOutput, process.standardError) = (out, FileHandle.nullDevice)
  guard (try? process.run()) != nil else { return "" }
  let said = out.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  return String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}
