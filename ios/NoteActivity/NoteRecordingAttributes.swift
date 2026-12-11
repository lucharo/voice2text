import ActivityKit
import Foundation

struct NoteRecordingAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    let saving: Bool
  }

  let recordingID: String
  let startedAt: Date
}
