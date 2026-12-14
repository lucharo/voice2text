import ActivityKit
import SwiftUI
import WidgetKit

@main struct NoteRecordingWidgets: WidgetBundle {
  var body: some Widget { NoteRecordingWidget() }
}

struct NoteRecordingWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: NoteRecordingAttributes.self) { context in
      HStack {
        status(context)
        Spacer()
        if !context.state.saving { save(context) }
      }
      .padding()
      .widgetURL(URL(string: "v2t://notes"))
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.bottom) {
          HStack {
            status(context)
            Spacer()
            if !context.state.saving { save(context) }
          }
          .padding(.horizontal, 8)
        }
      } compactLeading: {
        Image(systemName: context.state.saving ? "ellipsis" : "mic.fill")
          .accessibilityLabel(context.state.saving ? "Saving note" : "Recording note")
      } compactTrailing: {
        if !context.state.saving {
          Text(context.attributes.startedAt, style: .timer).monospacedDigit().frame(width: 44)
        }
      } minimal: {
        Image(systemName: context.state.saving ? "ellipsis" : "mic.fill")
          .accessibilityLabel(context.state.saving ? "Saving note" : "Recording note")
      }
      .widgetURL(URL(string: "v2t://notes"))
    }
  }

  private func status(_ context: ActivityViewContext<NoteRecordingAttributes>) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Label(context.state.saving ? "Saving note" : "Recording note", systemImage: context.state.saving ? "ellipsis" : "mic.fill")
        .font(.headline)
      if !context.state.saving {
        Text(context.attributes.startedAt, style: .timer).monospacedDigit().foregroundStyle(.secondary)
      }
    }
  }

  private func save(_ context: ActivityViewContext<NoteRecordingAttributes>) -> some View {
    Button(intent: SaveNoteIntent(recordingID: context.attributes.recordingID)) {
      Label("Save", systemImage: "stop.fill")
    }
    .buttonStyle(.borderedProminent)
    .accessibilityLabel("Stop and save note")
  }
}
