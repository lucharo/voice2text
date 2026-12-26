import Foundation
import V2TCore
import V2TStore

/// v2t at work: it hears the hotkey, and does what the Mac app and `v2t` ask of a running engine with a signal, as Python's
/// does (`run` in v2t/app.py).
public final class Engine: Sendable {
  public struct Failure: Error, CustomStringConvertible { public let description: String }
  public enum End: Sendable { case stop, restart }

  /// Makes what hears the hotkey: whether that starts nothing just now, and who gets the commands.
  public typealias Hearing = @Sendable (Hotkey, @escaping @Sendable () -> Bool, @escaping @Sendable (DictationCommand) -> Void)
    -> any HotkeySource

  private let folder: StoreFolder, models: any Models, microphone: any AudioInput, recorder: Recorder, keys: any HotkeySource
  private let asked: AsyncStream<Request>, ask: AsyncStream<Request>.Continuation, signals: Signals
  enum Request: Sendable { case reload, undo, restart, end(End) }

  /// `ownMicrophone` is the Mac's own, to listen for the wake phrase with. Throws where the settings do not load.
  /// With start flags, `fixed` holds the settings for this run and SIGHUP must not replace them.
  public init(
    in folder: StoreFolder, version: String, models: any Models, microphone: any AudioInput, ownMicrophone: any AudioInput,
    desktop: any Desktop, fixed: Settings? = nil, hearing: Hearing
  ) throws {
    (self.folder, self.models, self.microphone) = (folder, models, microphone)
    (asked, ask) = AsyncStream.makeStream()
    signals = Signals { [ask] in ask.yield($0) }  // before the settings are read: the Mac app sends one when it has changed them
    let settings = try fixed ?? Settings.read(in: folder), link = Link()
    microphone.use(settings.microphone)
    recorder = Recorder(
      Self.equipment(settings, models), in: folder, version: version, microphone: microphone, ownMicrophone: ownMicrophone,
      desktop: desktop, reloadable: fixed == nil
    ) { link.keys }
    keys = hearing(settings.hotkey, { folder.hotkeyIsPaused }) { [recorder] in recorder.perform($0) }
    link.keys = keys
  }

  /// Runs until a signal or `request` ends it. Throws where the hotkey cannot be heard.
  public func run() async throws -> End {
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(500))
    timer.setEventHandler { [keys, recorder] in
      recorder.hotkey(isOn: keys.keepOn())
      recorder.keepOn()
    }
    timer.activate()
    defer { timer.cancel() }
    guard keys.start() else {
      await recorder.finish()  // it may listen for the wake phrase already
      throw Failure(description: "macOS does not let v2t hear the hotkey: it needs the Accessibility permission")
    }

    var end = End.stop
    requests: for await request in asked {
      switch request {
      case .reload: if recorder.reloadable { reload() }
      case .undo: keys.undo()
      case .restart: recorder.whenDone { [ask] in ask.yield(.end(.restart)) }  // not in the middle of a dictation
      case .end(let how):
        end = how
        break requests
      }
    }
    keys.stop()
    await recorder.finish()
    return end
  }

  func request(_ request: Request) { ask.yield(request) }

  /// Takes config.toml as it is now. Only a model that has changed is loaded again, once the old one is gone, even one that
  /// was still loading: a Mac with 16 GB does not hold both.
  private func reload() {
    let settings: Settings
    do { settings = try Settings.read(in: folder) } catch {
      log("The settings do not load, so the old ones stay: \(error)")
      return recorder.report("config.toml does not load, so the old settings stay: \(error)")
    }
    keys.use(settings.hotkey)
    microphone.use(settings.microphone)
    recorder.change { [models] old, writing in Self.equipment(settings, models, after: old, writing) }
  }

  private static func equipment(
    _ settings: Settings, _ models: any Models, after old: Equipment? = nil, _ writing: Task<Void, Never>? = nil
  ) -> Equipment {
    let speech = models.speech(for: settings), cleanup = settings.cleanupEnabled ? models.cleanup(for: settings) : nil
    var heard: Task<any SpeechModel, any Error>?, cleaned: Task<any CleanupModel, any Error>?
    if let old, old.speechID == speech.id, !old.speechFailed { heard = old.speech }
    if let old, old.cleanerID == cleanup?.id, !old.cleanerFailed { cleaned = old.cleaner }
    let listener = heard ?? load(speech, after: writing, old?.speech)
    let cleaner = cleanup.map { cleaned ?? load($0, after: writing, old?.cleaner) }
    var equipment = Equipment(settings: settings, speech: listener, cleaner: cleaner)
    (equipment.speechName, equipment.speechLabel, equipment.previews) = (speech.name, speech.label, speech.previews)
    (equipment.cleanerName, equipment.cleanerLabel) = (cleanup?.name ?? "", cleanup?.label ?? "")
    (equipment.speechID, equipment.cleanerID) = (speech.id, cleanup?.id ?? "")
    equipment.notice = [speech.notice, cleanup?.notice].compactMap { $0 }.joined(separator: " ")
    equipment.wake = { cleans in
      async let _: Void = { if let model = try? await listener.value { await speech.wake(model) } }()
      if cleans, let cleanup, let model = try? await cleaner?.value { await cleanup.wake(model) }
    }
    return equipment
  }

  private static func load<Model>(
    _ choice: ModelChoice<Model>, after writing: Task<Void, Never>?, _ old: Task<Model, any Error>?
  ) -> Task<Model, any Error> {
    // a task of its own, which lets go of the old model as it ends
    let isFree = Task(priority: .userInitiated) {
      await writing?.value
      _ = await old?.result
    }
    return Task(priority: .userInitiated) {
      await isFree.value
      try Task.checkCancellation()
      let began = ProcessInfo.processInfo.systemUptime
      do {
        let model = try await choice.load()
        log("\(choice.label) loaded (\(String(format: "%.1fs", ProcessInfo.processInfo.systemUptime - began)))")
        return model
      } catch {
        if !Task.isCancelled { log("\(choice.label) did not load: \(error)") }
        throw error
      }
    }
  }
}

/// Hears the process's signals for as long as this lives.
private final class Signals: @unchecked Sendable {
  private let sources: [any DispatchSourceSignal]

  init(_ send: @escaping @Sendable (Engine.Request) -> Void) {
    let meanings: [(Int32, Engine.Request)] = [
      (SIGHUP, .reload), (SIGUSR1, .undo), (SIGUSR2, .restart), (SIGTERM, .end(.stop)), (SIGINT, .end(.stop)),
    ]
    sources = meanings.map { number, meaning in
      signal(number, SIG_IGN)  // else it ends the process before its source hears of it
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
      source.setEventHandler { send(meaning) }
      source.activate()
      return source
    }
  }

  deinit { for source in sources { source.cancel() } }
}

/// The recorder asks the keys, which send to the recorder.
private final class Link: @unchecked Sendable {  // set before the first command
  weak var keys: (any HotkeySource)?
}
