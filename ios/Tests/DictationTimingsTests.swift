import Foundation
import Testing
import UIKit
@testable import V2T

@MainActor struct DictationTimingsTests {
  @Test func summaryNamesEachStage() {
    let t = DictationTimings(audio: 45.2, speech: 0.08, cleanup: 1.24, total: 1.4, piecesWhileRecording: 3)

    #expect(t.summary == "Ready in 1.4 s · speech 0.1 s, cleanup 1.2 s · 45 s spoken")
  }

  @Test func summaryLeavesOutCleanupThatDidNotRun() {
    let t = DictationTimings(audio: 6.3, speech: 0.09, cleanup: nil, total: 0.1)

    #expect(t.summary == "Ready in 0.1 s · speech 0.1 s · 6.3 s spoken")
  }

  func dictation(_ text: String, _ timings: DictationTimings?) -> Dictation {
    Dictation(text: text, date: Date(timeIntervalSince1970: 1_000), language: "en", timings: timings)
  }

  @Test func statsNameWordsAndEachStage() {
    let d = dictation("Call me back  after\nlunch.", DictationTimings(audio: 45.2, speech: 0.08, cleanup: 1.24, total: 1.4, piecesWhileRecording: 3))

    #expect(d.stats == [
      DictationStat(symbol: "text.alignleft", text: "5 words", spoken: "5 words"),
      DictationStat(symbol: "waveform", text: "0.1 s", spoken: "speech 0.1 seconds"),
      DictationStat(symbol: "sparkles", text: "1.2 s", spoken: "cleanup 1.2 seconds"),
      DictationStat(symbol: "mic", text: "45 s", spoken: "45 seconds spoken"),
    ])
  }

  @Test func statsLeaveOutCleanupThatDidNotRun() {
    let d = dictation("Hola", DictationTimings(audio: 6.3, speech: 0.09, cleanup: nil, total: 0.1))

    #expect(d.stats == [
      DictationStat(symbol: "text.alignleft", text: "1 word", spoken: "1 word"),
      DictationStat(symbol: "waveform", text: "0.1 s", spoken: "speech 0.1 seconds"),
      DictationStat(symbol: "mic", text: "6.3 s", spoken: "6.3 seconds spoken"),
    ])
  }

  @Test func aDictationSavedBeforeTimingsShowsItsWordsOnly() {
    let d = dictation("Mañana a las nueve.", nil)

    #expect(d.stats == [DictationStat(symbol: "text.alignleft", text: "4 words", spoken: "4 words")])
  }

  @Test func historySavedBeforeTimingsStillLoads() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-timings-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appending(path: "history.json")
    let id = UUID()
    try Data("""
      [{"id":"\(id.uuidString)","text":"hello","date":"2026-11-01T10:00:00Z","language":"en"}]
      """.utf8).write(to: file)

    let history = History(file: file)

    #expect(history.items == [Dictation(id: id, text: "hello", date: Date(timeIntervalSince1970: 1_793_527_200), language: "en")])
  }

  @Test func timingsSurviveARelaunch() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-timings-\(UUID().uuidString)")
    let file = dir.appending(path: "history.json")
    let d = Dictation(text: "hi", date: Date(timeIntervalSince1970: 1_000), language: "en",
                      timings: DictationTimings(audio: 20, speech: 0.1, cleanup: 1.1, total: 1.3, piecesWhileRecording: 1))

    try History(file: file).add(d)

    #expect(History(file: file).items == [d])
  }

  @Test func theKeyboardNamesEachStageAfterDone() {
    #expect([DictationState.transcribing, .cleaningUp].map(\.waitingLabel) == ["Transcribing…", "Cleaning up…"])
  }

  @Test func theWaitTicksInTenthsSinceDone() {
    let en = Locale(identifier: "en_GB"), es = Locale(identifier: "es_ES")

    let labels = [
      DictationState.transcribing.waitingLabel(elapsed: 0, locale: en),
      DictationState.cleaningUp.waitingLabel(elapsed: 0.86, locale: en),  // rounded down: never ahead of the clock
      DictationState.cleaningUp.waitingLabel(elapsed: 12.04, locale: es),
      DictationState.doneLabel(elapsed: 1.45, locale: en),
    ]

    #expect(labels == ["Transcribing 0.0 s", "Cleaning up 0.8 s", "Cleaning up 12,0 s", "Done in 1.4 s"])
  }
}

@MainActor struct DictationWaitTimerTests {
  private let t0 = Date(timeIntervalSince1970: 10_000)

  @Test func heartbeatLapseMidTranscriptionKeepsEarlierStopTimeForSameRequest() throws {
    var timer = DictationWaitTimer()
    let id = "req-1"

    // Done tapped at t0 while listening; toggle() echoes .listening before the app moves to .transcribing
    timer.stateChanged(to: .listening, requestId: id, cancelled: false, at: t0.addingTimeInterval(-5))
    timer.stopTapped(requestId: id, at: t0)
    timer.stateChanged(to: .listening, requestId: id, cancelled: false, at: t0.addingTimeInterval(0.01))
    #expect(timer.stateChanged(to: .transcribing, requestId: id, cancelled: false, at: t0.addingTimeInterval(0.1)) == t0)

    // heartbeat lapses over 3 s: panel hides (.needsApp)
    #expect(timer.stateChanged(to: .needsApp, requestId: id, cancelled: false, at: t0.addingTimeInterval(3.5)) == nil)

    // heartbeat returns while still transcribing (then cleaning up) for the same request: keeps t0
    #expect(timer.stateChanged(to: .transcribing, requestId: id, cancelled: false, at: t0.addingTimeInterval(4.5)) == t0)
    #expect(timer.stateChanged(to: .cleaningUp, requestId: id, cancelled: false, at: t0.addingTimeInterval(5.2)) == t0)

    // text arrives at t0 + 6.0 s while panel is still up, then .idle closes the panel: "Done in" spans the lapse
    timer.textArrived(requestId: id, cancelled: false, at: t0.addingTimeInterval(6.0))
    #expect(timer.takeDoneIn(panelHidden: false) == nil)
    timer.stateChanged(to: .idle, requestId: id, cancelled: false, at: t0.addingTimeInterval(6.05))
    let raw = timer.takeDoneIn(panelHidden: true)
    let doneIn = try #require(raw)
    #expect(abs(doneIn - 6.0) < 1e-6)
    #expect(timer.takeDoneIn(panelHidden: true) == nil)
  }

  @Test func reopeningForADifferentRequestStartsAFreshWait() throws {
    var timer = DictationWaitTimer()

    timer.stateChanged(to: .listening, requestId: "req-1", cancelled: false, at: t0.addingTimeInterval(-3))
    timer.stopTapped(requestId: "req-1", at: t0)
    timer.stateChanged(to: .transcribing, requestId: "req-1", cancelled: false, at: t0.addingTimeInterval(0.1))
    timer.stateChanged(to: .needsApp, requestId: "req-1", cancelled: false, at: t0.addingTimeInterval(3.5))

    let tNew = t0.addingTimeInterval(5.0)
    #expect(timer.stateChanged(to: .transcribing, requestId: "req-2", cancelled: false, at: tNew) == tNew)

    timer.textArrived(requestId: "req-2", cancelled: false, at: tNew.addingTimeInterval(1.2))
    let raw = timer.takeDoneIn(panelHidden: true)
    let doneIn = try #require(raw)
    #expect(abs(doneIn - 1.2) < 1e-6)
  }

  @Test func idleBeforeTextStillReportsDoneInForSameRequest() throws {
    var timer = DictationWaitTimer()
    let id = "req-1"

    timer.stateChanged(to: .listening, requestId: id, cancelled: false, at: t0.addingTimeInterval(-2))
    timer.stopTapped(requestId: id, at: t0)
    timer.stateChanged(to: .idle, requestId: id, cancelled: false, at: t0.addingTimeInterval(1.3))
    timer.textArrived(requestId: id, cancelled: false, at: t0.addingTimeInterval(1.4))

    let raw = timer.takeDoneIn(panelHidden: true)
    let doneIn = try #require(raw)
    #expect(abs(doneIn - 1.4) < 1e-6)
  }

  @Test func cancelClearsStopTimeAndDropsDoneIn() {
    var timer = DictationWaitTimer()
    let id = "req-1"

    timer.stateChanged(to: .listening, requestId: id, cancelled: false, at: t0.addingTimeInterval(-2))
    timer.stopTapped(requestId: id, at: t0)
    timer.stateChanged(to: .transcribing, requestId: id, cancelled: false, at: t0.addingTimeInterval(0.1))
    timer.reset()
    timer.stateChanged(to: .idle, requestId: "req-cancelled", cancelled: true, at: t0.addingTimeInterval(0.2))
    timer.textArrived(requestId: id, cancelled: false, at: t0.addingTimeInterval(1.0))

    #expect(timer.stopped == nil)
    #expect(timer.takeDoneIn(panelHidden: true) == nil)
  }

  @Test func newListeningAfterSilentIdleClearsStaleStopTimeEvenWithSameRequestId() {
    var timer = DictationWaitTimer()
    let id = "req-1"

    timer.stateChanged(to: .listening, requestId: id, cancelled: false, at: t0.addingTimeInterval(-2))
    timer.stopTapped(requestId: id, at: t0)
    timer.stateChanged(to: .idle, requestId: id, cancelled: false, at: t0.addingTimeInterval(1.0))

    // later recording starts without text arriving for the previous one
    let tLater = t0.addingTimeInterval(60.0)
    timer.stateChanged(to: .listening, requestId: id, cancelled: false, at: tLater)
    #expect(timer.stateChanged(to: .transcribing, requestId: id, cancelled: false, at: tLater.addingTimeInterval(2.0)) == tLater.addingTimeInterval(2.0))
  }

  @Test func emptyRequestIdDoesNotCarryStopTimeAcrossAHide() {
    var timer = DictationWaitTimer()

    #expect(timer.stateChanged(to: .transcribing, requestId: "", cancelled: false, at: t0) == t0)
    #expect(timer.stateChanged(to: .needsApp, requestId: "", cancelled: false, at: t0.addingTimeInterval(3.5)) == nil)
    let tReopen = t0.addingTimeInterval(4.5)
    #expect(timer.stateChanged(to: .transcribing, requestId: "", cancelled: false, at: tReopen) == tReopen)
  }

  @Test func quickLoadsShowOnlyTheSpinnerAndOnlyUpdatesExplainTheWait() {
    let reload = DictationProgress.loading(since: t0, afterUpdate: false)
    let update = DictationProgress.loading(since: t0, afterUpdate: true)
    #expect(reload.label(at: t0.addingTimeInterval(0.9)).isEmpty)
    #expect(update.label(at: t0).isEmpty)
    #expect(reload.label(at: t0.addingTimeInterval(1)) == "Loading model…")
    #expect(update.label(at: t0.addingTimeInterval(1)) == "Loading the model after\nthe update… Just a moment!")
  }

  @Test func compactPanelFitsTheUpdateAndTimesOnlyTheDecode() throws {
    let panel = RecordingPanel(isCompact: true)
    panel.frame = CGRect(x: 0, y: 0, width: 320, height: RecordingPanel.stripHeight)
    defer { panel.stopTimer() }
    panel.show(.listening, bottomRow: .zero)
    panel.layoutIfNeeded()  // a narrow recording timer precedes the two-line message
    let stop = Date().addingTimeInterval(-8)
    panel.liveProgress = { .loading(since: stop, afterUpdate: true) }
    panel.show(.transcribing, bottomRow: .zero, stoppedAt: stop)
    panel.layoutIfNeeded()
    let status = try #require(panel.subviews.compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "v2t.recording.status" })
    #expect(status.text == "Loading the model after\nthe update… Just a moment!")
    #expect(status.accessibilityLabel == status.text)
    #expect(status.accessibilityValue == nil)
    #expect(status.intrinsicContentSize.width <= status.bounds.width)
    #expect(panel.bounds.contains(status.frame))
    let decode = Date()
    panel.liveProgress = { .transcribing(since: decode) }
    panel.show(.transcribing, bottomRow: .zero, stoppedAt: stop)
    panel.layoutIfNeeded()
    #expect(status.accessibilityLabel == "Transcribing…")
    #expect(status.text?.hasPrefix("Transcribing 0") == true)
    #expect(status.numberOfLines == 1)
    #expect(status.intrinsicContentSize.width <= status.bounds.width)
    #expect(panel.stoppedAt == stop)
  }

  @Test func recordingPanelKeepsEarlierStopTimeWhenReopenedAfterHide() {
    let panel = RecordingPanel(isCompact: true)
    let earlier = Date().addingTimeInterval(-4.2)
    defer { panel.stopTimer() }

    panel.show(.transcribing, bottomRow: .zero, stoppedAt: earlier)
    #expect(panel.stoppedAt == earlier)

    panel.hide()
    #expect(panel.isHidden)
    #expect(panel.stoppedAt == nil)

    panel.show(.transcribing, bottomRow: .zero, stoppedAt: earlier)
    #expect(panel.stoppedAt == earlier)
    let status = panel.subviews.compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "v2t.recording.status" }
    let allowed = stride(from: 4.2, through: 5.5, by: 0.1).map { DictationState.transcribing.waitingLabel(elapsed: $0) }
    #expect(allowed.contains(status?.text ?? ""))
  }
}

@MainActor struct TimingsExportTests {
  @Test func csvHasOneRowPerTimedDictationOldestFirstAndNoText() {
    let old = Dictation(text: "secret one", date: Date(timeIntervalSince1970: 1_793_527_200), language: "en",
                        timings: DictationTimings(audio: 45.2, speech: 0.08, cleanup: 1.24, total: 1.4, piecesWhileRecording: 3,
                                                  cleanedWhileRecording: 2))
    let untimed = Dictation(text: "before #123", date: Date(timeIntervalSince1970: 1_793_527_300), language: "en")
    let new = Dictation(text: "secret two", date: Date(timeIntervalSince1970: 1_793_527_400), language: "es",
                        timings: DictationTimings(audio: 6.3, speech: 0.09, cleanup: nil, total: 0.1))

    let csv = TimingsCSV.make([new, untimed, old])  // History keeps newest first

    #expect(csv == """
      date,language,audio_s,speech_s,cleanup_s,total_s,pieces_while_recording,cleaned_while_recording
      2026-11-01T10:00:00Z,en,45.20,0.080,1.240,1.400,3,2
      2026-11-01T10:03:20Z,es,6.30,0.090,,0.100,0,

      """)
  }

  @Test func wordEditsIgnoreCaseAndPunctuation() {
    #expect(wordEdits("um so the CAP app which was that", "So the CAP app. Which was that?") == 1)
    #expect(wordEdits("send it to me please", "Send it to me.") == 1)
    #expect(wordEdits("", "two words") == 2)
  }

  @Test func summaryTakesTheMedianOfEachModeAveragingTheMiddlePair() {
    let runs = [
      [CleanupRun(audio: 12.5, mode: "casual", seconds: 1.0, words: 10, wordsChanged: 1), CleanupRun(audio: 12.5, mode: "thorough", seconds: 2.0, words: 10, wordsChanged: 4)],
      [CleanupRun(audio: 12.5, mode: "casual", seconds: 1.2, words: 20, wordsChanged: 2), CleanupRun(audio: 12.5, mode: "thorough", seconds: 2.4, words: 20, wordsChanged: 6)],
      [CleanupRun(audio: 12.5, mode: "casual", seconds: 0.8, words: 5, wordsChanged: 0), CleanupRun(audio: 12.5, mode: "thorough", seconds: 1.6, words: 5, wordsChanged: 2)],
    ]

    #expect(CleanupComparison.summary(runs) == "casual 1.00 s, 1 words changed · thorough 2.00 s, 4 words changed")
    #expect(CleanupComparison.summary(Array(runs.prefix(2))) == "casual 1.10 s, 2 words changed · thorough 2.20 s, 5 words changed")
    #expect(CleanupComparison.csv(Array(runs.prefix(1))) == """
      dictation,audio_s,mode,cleanup_s,words,words_changed
      1,12.5,casual,1.000,10,1
      1,12.5,thorough,2.000,10,4

      """)
  }
}
