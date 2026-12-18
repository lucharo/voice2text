import SwiftUI

struct NotesView: View {
  @Environment(NoteCapture.self) private var capture
  @Environment(\.calendar) private var calendar
  @State private var deletionError = false
  @State private var notesSettings = false  // PROTOTYPE
  @AppStorage(Settings.noteShortcutRanKey, store: Settings.shared.defaults) private var shortcutRan: Double?

  var body: some View {
    List {
      if capture.saving || capture.hasUnfinishedNote || capture.message != nil {
        Section { unsaved }
      }
      if let error = capture.store.readError { Text(error).foregroundStyle(.secondary) }
      if capture.store.notes.isEmpty, capture.startedAt == nil, !capture.saving, !capture.hasUnfinishedNote {
        ContentUnavailableView("No notes yet", systemImage: "note.text",
                               description: Text("Tap the microphone to record a note."))
          .listRowSeparator(.hidden)
        if ActionButton.isOnThisDevice, shortcutRan == nil {
          NavigationLink("Record with the Action button") { ActionButtonSetupView() }
            .accessibilityIdentifier("v2t.notes.actionButton")
        }
      }
      ForEach(days, id: \.date) { day in
        Section(dayTitle(day.date)) {
          ForEach(day.notes) { note in
            NavigationLink { SavedNoteView(saved: note) } label: {
              NoteRow(note: note)
            }
            .swipeActions(allowsFullSwipe: false) {
              Button("Delete", systemImage: "trash", role: .destructive) {
                do { try capture.delete(note.id) } catch { deletionError = true }
              }
            }
          }
        }
      }
    }
    .listStyle(.plain)
    .navigationTitle("Notes")
    .toolbar {
      if Settings.shared.settingsPrototype == "C" {  // PROTOTYPE
        ToolbarItem(placement: .topBarLeading) {
          Button("Notes settings", systemImage: "gearshape") { notesSettings = true }.accessibilityIdentifier("v2t.notes.settings")
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button("Record a note", systemImage: "mic.fill") { Task { await capture.startInApp() } }
          .disabled(capture.startedAt != nil || capture.saving || capture.hasUnfinishedNote)
      }
    }
    .sheet(isPresented: $notesSettings) { NotesSettingsSheet() }
    .task { capture.store.load() }
    .onDisappear { capture.clearMessage() }
    .alert("Couldn't delete the note", isPresented: $deletionError) { Button("OK", role: .cancel) {} }
  }

  /// Only what is not in the list yet: a note being saved, and why one couldn't be.
  @ViewBuilder private var unsaved: some View {
    if capture.saving {
      ProgressView("Saving note…")
    } else {
      if let message = capture.message { Text(message).foregroundStyle(.secondary) }
      if capture.hasUnfinishedNote {
        Button("Finish saving note") { Task { await capture.retryUnfinishedNote() } }
      }
    }
  }

  private var days: [(date: Date, notes: [VoiceNote])] {
    Dictionary(grouping: capture.store.notes) { calendar.startOfDay(for: $0.date) }
      .sorted { $0.key > $1.key }.map { (date: $0.key, notes: $0.value) }
  }

  private func dayTitle(_ date: Date) -> String {
    if calendar.isDateInToday(date) { return "Today" }
    if calendar.isDateInYesterday(date) { return "Yesterday" }
    return date.formatted(date: .abbreviated, time: .omitted)
  }
}

/// A voice note in the list: its words, then its sound, length and time. A note from before v2t kept the sound shows the
/// time alone.
private struct NoteRow: View {
  let note: VoiceNote

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(note.text).lineLimit(2)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) { sound; Spacer(); time }
        VStack(alignment: .leading, spacing: 4) { HStack(spacing: 8) { sound }; time }
      }
      .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
      if note.sending == .waiting {
        Label("Waiting to send", systemImage: "clock").font(.footnote).foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var sound: some View {
    if let sound = note.sound {
      StillWave(levels: sound.levels.map { Float($0) / 100 }).frame(width: 84, height: 16)
      Text(NoteSound.clock(sound.length)).accessibilityLabel(NoteSound.spoken(sound.length))
    }
  }

  private var time: some View { Text(note.date.formatted(date: .omitted, time: .shortened)) }
}
