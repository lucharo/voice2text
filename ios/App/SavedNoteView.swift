import SwiftUI

struct SavedNoteView: View {
  @Environment(NoteCapture.self) private var capture
  let saved: VoiceNote
  /// As the store has it now: its sending goes on while the page is open.
  private var note: VoiceNote { capture.store.notes.first { $0.id == saved.id } ?? saved }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack(spacing: 8) {
          Text(note.date.formatted(date: .abbreviated, time: .shortened))
          if let sound = note.sound {
            Text(verbatim: "·").accessibilityHidden(true)
            Text(NoteSound.clock(sound.length)).accessibilityLabel(NoteSound.spoken(sound.length))
          }
        }
        .font(.subheadline).foregroundStyle(.secondary)
        Text(note.text).textSelection(.enabled)
        if let webhook = capture.webhook { NoteSendingStatus(note: note, webhook: webhook) }
      }
      .padding(20).frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity)
    }
    .navigationTitle("Note")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { ShareLink(item: note.text) }
  }
}
