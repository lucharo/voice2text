import Foundation
import SQLite3

// The window's pages: History read from old and new history.sqlite files, grouped by day with the iPhone's
// timings; the one-line model menu's wording; the settings that go through the menu app's actions; and the
// dictionary page writing dictionary.txt without the iPhone's change notes.
// Compiled alongside v2t/native/AppWindow.swift, SettingsPages.swift and dictionary/ by tests/native/run.zsh.

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
    print("ok   \(message)")
}

private func database(_ url: URL, _ statements: [String]) {
    var db: OpaquePointer?
    sqlite3_open(url.path, &db)
    for statement in statements { sqlite3_exec(db, statement, nil, nil, nil) }
    sqlite3_close(db)
}

@main
struct WindowPagesTests {
    static func main() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-window-pages-\(getpid())")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // History, from a file an older engine wrote: no stt_s, cleanup_s or app columns
        let old = folder.appendingPathComponent("old.sqlite")
        database(old, [
            "CREATE TABLE transcriptions (id INTEGER PRIMARY KEY, ts TEXT NOT NULL, audio_s REAL, raw TEXT, clean TEXT)",
            "INSERT INTO transcriptions VALUES (1, '2026-12-17T10:00:00+00:00', 3.0, 'so um hello', 'Hello.')",
        ])
        let state = AppState()
        state.historyFile = old
        let fromOld = state.history(search: "")
        check(fromOld.count == 1 && fromOld[0].clean == "Hello." && fromOld[0].speechSeconds == nil && fromOld[0].app.isEmpty,
              "an older history without timing or app columns still lists its dictations")

        // and from today's engine
        let new = folder.appendingPathComponent("new.sqlite")
        database(new, [
            "CREATE TABLE transcriptions (id INTEGER PRIMARY KEY, ts TEXT NOT NULL, audio_s REAL, stt_s REAL, cleanup_s REAL,"
                + " raw TEXT, clean TEXT, app TEXT)",
            "INSERT INTO transcriptions VALUES (1, '2026-12-16T09:00:00+00:00', 13.0, 0.1, 0.6, 'a', 'A.', 'Slack')",
            "INSERT INTO transcriptions VALUES (2, '2026-12-17T09:00:00+00:00', 109.0, 0.11, NULL, 'b c', 'B c.', 'fluide')",
            "INSERT INTO transcriptions VALUES (3, '2026-12-17T11:00:00+00:00', 2.0, 0.05, 0.4, 'd', '', NULL)",
        ])
        state.historyFile = new
        let entries = state.history(search: "")
        check(entries.map(\.id) == [3, 2, 1], "History lists newest first")
        check(entries[1].speechSeconds == 0.11 && entries[1].cleanupSeconds == nil && entries[1].app == "fluide",
              "History reads speech time, cleanup time and the app")
        check(entries[0].app.isEmpty, "a dictation with no app reads as none")

        // grouped by day, newest day first, each day's dictations in order
        let days = HistoryDay.group(entries)
        check(days.count == 2 && days[0].entries.map(\.id) == [3, 2] && days[1].entries.map(\.id) == [1],
              "History groups dictations by day")
        let undated = HistoryEntry(id: 9, date: nil, seconds: nil, raw: "x", clean: "x")
        check(HistoryDay.group([undated]).first?.title == "Undated", "a dictation with no date gets its own day")

        check(HistoryStats.seconds(0.11) == "0.1 s" && HistoryStats.seconds(13.4) == "13 s"
              && HistoryStats.seconds(109) == "1 min 49 s", "timings read 0.1 s, 13 s, 1 min 49 s as on the iPhone")

        // the model menu's wording
        let downloaded = ModelRow(["id": "qwen", "label": "Qwen3.5 0.8B (default)", "size_gb": 0.65, "downloaded": true,
                                   "available": true, "set": [["cleanup.model", "q"]]])
        let toDownload = ModelRow(["id": "mlx", "label": "Parakeet v3 · MLX", "size_gb": 2.5, "downloaded": false,
                                   "available": true, "set": [["transcription.backend", "parakeet"]]])
        let missing = ModelRow(["id": "apple", "label": "Apple Intelligence", "available": false,
                                "note": "needs macOS 26", "set": [["cleanup.engine", "apple"]]])
        check(ModelLine.choice(downloaded) == "Qwen3.5 0.8B · on this Mac (recommended)", "a downloaded model says so")
        check(ModelLine.choice(toDownload) == "Parakeet v3 · MLX · 2.5 GB to download", "a model to fetch names its size")
        check(ModelLine.choice(missing) == "Apple Intelligence · needs macOS 26" && !missing.pickable,
              "a model this Mac cannot run says why and cannot be picked")

        // settings go through the menu app's actions
        var chosen: [[String]] = []
        state.choose = { chosen.append($0) }
        state.liveWordsSwitch.wrappedValue = true
        check(chosen.last == ["transcription.live_transcript", "true"], "Show words while speaking sets live_transcript")
        var pill = ""
        state.choosePill = { pill = $0 }
        state.choosePill(AppState.pillStyles[1].0)
        check(pill == "bottom", "the Pill picker hands the menu app a placement it knows")
        check(WindowSection.allCases.first == .general && AppState().section == .general,
              "the window opens on General")

        // the dictionary page writes dictionary.txt only
        let file = folder.appendingPathComponent("dictionary.txt")
        try? "# header\nGSK\nteh => the\n".write(to: file, atomically: true, encoding: .utf8)
        let dictionary = PersonalDictionary(file: file, writer: "mac", recordsChanges: false)
        try? dictionary.addTerm("roborev")
        try? dictionary.addReplacement(heard: "v two t", written: "v2t")
        try? dictionary.remove("GSK")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(text == "# header\nteh => the\nroborev\nv two t => v2t\n", "adding and removing keep every other line")
        check(!FileManager.default.fileExists(atPath: dictionary.changesFile.path),
              "the Mac window leaves no iPhone change notes beside dictionary.txt")
        do {
            try dictionary.addTerm("ROBOREV")
            check(false, "a duplicate is refused")
        } catch {
            check(error.localizedDescription == "That's already in your dictionary.", "a duplicate is refused, in words")
        }
        print("WindowPagesTests: all passed")
    }
}
