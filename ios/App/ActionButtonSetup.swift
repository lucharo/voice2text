import AVFAudio
import SwiftUI

/// The iPhone's Action button can run Record a Voice Note, but only the person can put it there: iOS has no public way
/// for an app to assign the button, read what is on it, or open its page in Settings (checked against the iOS 27.2
/// SDK, #365). So v2t shows the steps, opens its own page in Settings, and knows only when the shortcut last ran.
enum ActionButton {
  /// iPhone 15 Pro (iPhone16,x) was the first with the button, and every iPhone since has it: the 16 family with the
  /// 16e (iPhone17,x), and the 17 family (iPhone18,x). A later iPhone is taken to have it too.
  static func exists(on model: String) -> Bool {
    guard model.hasPrefix("iPhone"), let family = Int(model.dropFirst("iPhone".count).prefix { $0 != "," }) else { return false }
    return family >= 16
  }

  // the Simulator's utsname names the Mac's chip; its environment names the iPhone it stands for
  static let isOnThisDevice = exists(
    on: ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? Recommendation.Device.hardwareModel)
}

/// Settings' Notes section: how to put Record a Voice Note on the Action button, with when it last ran.
struct ActionButtonRow: View {
  @AppStorage(Settings.noteShortcutRanKey, store: Settings.shared.defaults) private var ran: Double?
  var body: some View {
    NavigationLink { ActionButtonSetupView() } label: {
      VStack(alignment: .leading, spacing: 4) {
        Text("Action button")
        Text(ran.map { "Last recorded a note \(Date(timeIntervalSince1970: $0).formatted(.relative(presentation: .named)))" }
          ?? "Record a note without opening v2t")
          .font(.subheadline).foregroundStyle(.secondary)
      }
    }
    .accessibilityIdentifier("v2t.actionButton.open")
  }
}

struct ActionButtonSetupView: View {
  @Environment(\.scenePhase) private var scenePhase
  @State private var microphone = AVAudioApplication.shared.recordPermission

  var body: some View {
    List {
      Section {
        Text("Hold the Action button on the side of your iPhone to start a note. Hold it again to stop and save.")
      }
      if microphone != .granted {
        // a shortcut that runs in the background cannot ask for it
        Section {
          Button("Allow the microphone") { Task { await allowMicrophone() } }
            .accessibilityIdentifier("v2t.actionButton.microphone")
        } footer: {
          Text("The button can't ask for this, so allow it here first.")
        }
      }
      Section {
        StepLine(number: 1, text: "Open Settings. If it shows v2t's page, go back to the first one.")
        StepLine(number: 2, text: "Tap **Action Button**, then swipe to **Shortcut**.")
        StepLine(number: 3, text: "Tap **Choose a Shortcut**.")
        StepLine(number: 4, text: "Under **v2t**, choose **Record a Voice Note**.")
        Button("Open Settings") { openSettings() }
          .accessibilityIdentifier("v2t.actionButton.settings")
      } header: {
        Text("Set it up")
      } footer: {
        Text("iOS lets no app open the Action Button page or change the button for you.")
      }
    }
    .onChange(of: scenePhase) { microphone = AVAudioApplication.shared.recordPermission }  // allowed in Settings meanwhile
    .navigationTitle("Action button")
    .navigationBarTitleDisplayMode(.inline)
    .frame(maxWidth: 720)
    .frame(maxWidth: .infinity)
    .background(Color(.systemGroupedBackground))
  }

  private func allowMicrophone() async {
    // iOS asks once; after a no, only Settings can change it
    if microphone == .denied { openSettings() }
    else { _ = await AVAudioApplication.requestRecordPermission() }
    microphone = AVAudioApplication.shared.recordPermission
  }

  private func openSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
  }
}
