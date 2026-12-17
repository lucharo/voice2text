import SwiftUI

struct NotesView: View {
  @Environment(NoteCapture.self) private var capture
  @Environment(\.calendar) private var calendar
  @State private var deletionError = false
  @AppStorage(Settings.noteShortcutRanKey, store: Settings.shared.defaults) private var shortcutRan: Double?

  var body: some View {
    List {
      if capture.startedAt != nil || capture.saving || capture.hasUnfinishedNote || capture.message != nil {
        Section { recordingStatus }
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
              VStack(alignment: .leading, spacing: 4) {
                Text(note.text).lineLimit(2)
                if note.sending == .waiting {
                  Label("Waiting to send", systemImage: "clock").font(.footnote).foregroundStyle(.secondary)
                }
              }
              .padding(.vertical, 4)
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
      ToolbarItem(placement: .topBarTrailing) {
        Button("Record a note", systemImage: "mic.fill") { Task { await capture.startInApp() } }
          .disabled(capture.startedAt != nil || capture.saving || capture.hasUnfinishedNote)
      }
    }
    .task { capture.store.load() }
    .alert("Couldn't delete the note", isPresented: $deletionError) { Button("OK", role: .cancel) {} }
  }

  @ViewBuilder private var recordingStatus: some View {
    if let started = capture.startedAt {
      Label("Recording note", systemImage: "mic.fill").font(.headline)
      Text(started, style: .timer).monospacedDigit()
      Button("Stop and save", systemImage: "stop.fill") { Task { await capture.stopInApp() } }
    } else if capture.saving {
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
