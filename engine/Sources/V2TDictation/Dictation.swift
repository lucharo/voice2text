import Foundation
import V2TCleanup
import V2TCore
import V2TPieces
import V2TStore

/// One dictation on its way from sound to pasted text, in the order it happens.
struct Dictation {
  struct Problem: Error, CustomStringConvertible { let description: String }

  let take: Take, equipment: Equipment, recorder: Recorder
  fileprivate let dictionary: UserDictionary?
  private let cleans: Bool
  private var settings: Settings { equipment.settings }

  init(take: Take, equipment: Equipment, recorder: Recorder) {
    (self.take, self.equipment, self.recorder) = (take, equipment, recorder)
    cleans = equipment.cleans(take.app)
    do { dictionary = try UserDictionary.read(in: recorder.folder) } catch {
      dictionary = nil
      log("Could not read the dictionary: \(error)")
    }
  }

  /// Follows the recording to its end, then writes and pastes it. Gives a warning where the microphone seems to have heard no
  /// speech. Throws why nothing was pasted, or `CancellationError`.
  func write() async throws -> String? {
    async let _ = equipment.wake(cleans)
    var early = EarlyCleanup(), transcriber: PieceTranscriber?
    let speech = await equipment.speech.result
    if case .success(let model) = speech {
      await equipment.wakeSpeech(model)
      take.note { $0.speechReadyAt = ProcessInfo.processInfo.systemUptime }
      if take.isFinished { recorder.say(.transcribing, of: take) }
      await model.favour(settings.favourDictionary ? dictionary?.favoured ?? [] : [])
      transcriber = await follow(with: model, &early)
    } else {
      for await _ in take.news {}
    }
    try Task.checkCancellation()

    let samples = take.audio(), date = take.cutOff ?? Date(), facts = take.facts
    guard !samples.isEmpty else { return nil }
    recorder.say(.transcribing, of: take)
    let kept = keep(samples, from: date)
    take.note { $0.isKept = kept != nil }
    let levels = AudioLevels(samples), seconds = Double(samples.count) / 16_000
    var row = levels.record
    row["ts"] = .text(History.time(date))
    row["trigger"] = take.cutOff != nil ? nil : take.phrase != nil ? "wake" : facts.isHandsFree ? "latched" : "hold"
    row["device"] = facts.microphone.map { .text($0) }
    row["input_switched_to"] = facts.switchedTo.map { .text($0) }
    row["sample_rate"] = 16_000
    row["audio_s"] = Self.rounded(seconds, 100)
    row["backend"] = .text(settings.offeredSpeech.model.backend)
    row["model"] = .text(equipment.speechName)

    let warning = levels.warning(seconds: seconds, microphone: facts.switchedTo ?? facts.microphone)
    row["level_warning"] = warning.map { .text($0) }
    do {
      if levels.isDead {
        recorder.openMicrophoneSettings()
        throw Problem(description: "No audio captured. Check Microphone permission, then restart the launching app.")
      }
      guard let transcriber else {
        guard case .failure(let error) = speech else { return nil }
        throw Problem(description: "The speech model did not load: \(error)")
      }
      let heard = try await text(of: samples, from: transcriber, &row), raw = said(heard)
      if raw.isEmpty, !heard.isEmpty {
        log("Only the wake phrase was said")
        return nil
      } else if raw.isEmpty {
        log("No speech detected")
        row["outcome"] = "error: no speech detected"
      } else {
        try await deliver(raw, early, &row)
        row["outcome"] = take.cutOff == nil ? "pasted" : "recovered"
      }
    } catch is CancellationError {
      throw CancellationError()  // it can come back, and has its row then
    } catch {
      row["outcome"] = .text("error: \(error)")
      save(row, kept)
      throw error
    }
    let isWritten = save(row, kept)
    if row["clean"] != nil { take.note { $0.isWritten = isWritten } }
    if let warning, take.cutOff == nil { recorder.desktop.notify("v2t: check your microphone", warning) }
    return warning
  }

  /// Transcribes piece by piece while it is recorded, shows the words so far, and cleans the sentences that are settled.
  private func follow(with model: any SpeechModel, _ early: inout EarlyCleanup) async -> PieceTranscriber {
    let transcriber = model.dictation { [take] in !take.isCancelled }, step = settings.liveTranscript ? 16_000 : 80_000
    var given = 0, settled = 0, shown = 0  // samples: handed over, in a finished piece, in the words last shown
    for await _ in take.news {
      let new = take.audio(from: given)
      given += new.count
      await transcriber.add(new)
      let decoded = await transcriber.decodedSamples
      var texts = await transcriber.pieceTexts
      if let first = texts.first { texts[0] = said(first) }
      if decoded > settled {
        (settled, shown) = (decoded, decoded)
        recorder.say(.recording, of: take, partial: texts.joined(separator: " "))
        // strict cleanup must be given a quotation said aloud whole (`clean(_:as:_:)`), so then the rest is cleaned at the end
        let mayQuote = settings.cleanupMode == .strict && texts.contains { $0.lowercased().contains("quote") }
        if cleans, !mayQuote, let segment = early.stream.next(pieces: texts) { await early.clean(segment, with: self) }
      } else if equipment.previews, !take.isFinished, given - shown >= step {  // after that the text itself waits for it
        shown = given
        if let rest = try? await model.transcribe(take.audio(from: settled)) {
          recorder.say(.recording, of: take, partial: texts.isEmpty ? said(rest) : (texts + [rest]).joined(separator: " "))
        }
      }
    }
    return transcriber
  }

  /// `text`, which begins the dictation, without the wake phrase that did.
  private func said(_ text: String) -> String { take.phrase.map { WakePhrase.remove($0, from: text) } ?? text }

  /// The whole text, of which only the last piece is still to be done.
  private func text(of samples: [Float], from transcriber: PieceTranscriber, _ row: inout History.Record) async throws -> String {
    let (text, report) = try await transcriber.finish(samples)
    try Task.checkCancellation()
    let took = take.transcriptionSeconds
    row["streamed"] = .bool(report.piecesWhileRecording > 0 && !report.fellBack)
    row["stt_s"] = Self.rounded(took, 1000)
    log(
      "Transcribed \(text.count) characters (\(Self.seconds(took)) transcribing after release, \(report.piecesWhileRecording) pieces before it"
        + (report.fellBack ? "; a piece failed, so all of it again)" : ")"))
    return text
  }

  private func deliver(_ raw: String, _ early: EarlyCleanup, _ row: inout History.Record) async throws {
    row["raw"] = .text(raw)
    row["app"] = (take.app?.name ?? take.app?.bundle).map { .text($0) }
    row["mode"] = .text(settings.mode)
    row["processing_mode"] = cleans ? "cleanup" : "none"
    let said = try await cleans ? clean(raw, early, &row) : raw
    try Task.checkCancellation()

    let (text, fired) = dictionary?.apply(to: said) ?? (said, [])
    row["clean"] = .text(text)
    row["replacements"] = .int(Int64(fired.count))
    if take.cutOff != nil { return }
    let began = Self.now
    try await recorder.desktop.paste(text) { [take, recorder] in
      guard recorder.isOver(take.id) else { return false }  // Esc came first
      take.note { $0.isPasted = true }
      recorder.say(.delivering, of: take)  // the pill fades as the text lands
      return true
    }
    guard take.facts.isPasted else { throw CancellationError() }
    row["paste_s"] = Self.rounded(Self.now - began, 1000)
    log("Pasted (\(Self.seconds(Self.now - began)))")
  }

  private func clean(_ raw: String, _ early: EarlyCleanup, _ row: inout History.Record) async throws -> String {
    let model: any CleanupModel
    // The cleanup model can be loading throughout the speech decode. Only now are we waiting for it.
    take.note { $0.waitingForCleanup = true }
    recorder.say(.transcribing, of: take)
    // never pasted as it was heard: the user counts on it being cleaned (#212)
    do { model = try await equipment.cleaner!.value } catch {
      throw Problem(description: "The cleanup model did not load: \(error)")
    }
    recorder.say(.cleaning, of: take)
    var parts = early.parts, report = early.report, rest = raw
    if !parts.isEmpty {
      if let after = early.stream.rest(of: raw) {
        rest = after
        row["cleaned_while_recording"] = .int(Int64(early.stream.takenWords))
        row["early_cleanup_s"] = Self.rounded(early.seconds, 1000)
      } else {  // the text changed under the sentences cleaned already
        (parts, report) = ([], CleanupReport())
      }
    }
    let began = Self.now
    if !rest.isEmpty {
      let last = await model.clean(rest, as: settings, dictionary)
      parts.append(last.text)
      report += last.report
    }
    let took = Self.now - began
    row["cleanup_engine"] = .text(settings.cleanupEngine)
    row["cleanup_model"] = .text(equipment.cleanerName)
    row["cleanup_chunks"] = .int(Int64(report.chunks))
    row["cleanup_guarded"] = .int(Int64(report.guarded))
    row["cleanup_limited"] = .int(Int64(report.limited))
    row["cleanup_s"] = Self.rounded(took, 1000)
    let asHeard = report.guarded + report.limited + report.failed
    log("Cleaned (\(Self.seconds(took))): \(report.chunks) chunks, of which \(asHeard) stay as heard\(report.failure.map { " (\($0))" } ?? "")")
    return parts.joined(separator: " ")
  }

  // MARK: what is kept

  private func keep(_ samples: [Float], from date: Date) -> URL? {
    do { return try recorder.keep(samples, from: date) } catch {
      log("Could not keep the recording's audio: \(error)")
      return nil
    }
  }

  /// Whether the history has it.
  @discardableResult private func save(_ row: History.Record, _ kept: URL?) -> Bool {
    guard settings.saveHistory else { return false }
    do {
      let id = try recorder.history.append(row)
      do { if let kept { try recorder.name(kept, after: id) } } catch { log("Could not name the kept recording: \(error)") }
      return true
    } catch {
      log("Could not save the history: \(error)")
      return false
    }
  }

  fileprivate static var now: Double { ProcessInfo.processInfo.systemUptime }
  private static func rounded(_ value: Double, _ places: Double) -> JSONValue { .real((value * places).rounded() / places) }
  private static func seconds(_ value: Double) -> String { String(format: "%.2fs", value) }
}

/// The settled sentences of a recording, cleaned while it goes on, so that after it only the rest is left.
private struct EarlyCleanup {
  var stream = CleanupStream(), parts: [String] = [], report = CleanupReport(), seconds = 0.0

  mutating func clean(_ segment: String, with dictation: Dictation) async {
    guard let model = try? await dictation.equipment.cleaner?.value else { return parts.append(segment) }
    let began = Dictation.now
    let cleaned = await model.clean(segment, as: dictation.equipment.settings, dictation.dictionary)
    seconds += Dictation.now - began
    parts.append(cleaned.text)
    report += cleaned.report
  }
}

/// For v2t.log, which holds no dictated text.
/// Into the engine's log, which is its standard error.
public func log(_ text: String) { log(text, to: .standardError) }
/// A line that does not fit on a full disk is left out: `write(_:)` would end the app.
func log(_ text: String, to file: FileHandle) { try? file.write(contentsOf: Data("\(History.time()) \(text)\n".utf8)) }
