import SwiftUI

struct SavedNoteView: View {
  let note: VoiceNote

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        Text(note.date.formatted(date: .abbreviated, time: .shortened))
          .font(.subheadline).foregroundStyle(.secondary)
        Text(note.text).textSelection(.enabled)
      }
      .padding(20).frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity)
    }
    .navigationTitle("Note")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { ShareLink(item: note.text) }
  }
}
