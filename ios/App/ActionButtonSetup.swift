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

/// The page the Notes tab's hint opens: what the button does, then the steps.
struct ActionButtonSetupView: View {
  var body: some View {
    List {
      Section {
        Text("Hold the Action button on the side of your iPhone to start a note. Hold it again to stop and save.")
      }
      ActionButtonSections()
    }
    .navigationTitle("Action button")
    .navigationBarTitleDisplayMode(.inline)
    .frame(maxWidth: 720)
    .frame(maxWidth: .infinity)
    .background(Color(.systemGroupedBackground))
  }
}

/// How to put Record a Voice Note on the Action button, with when it last ran: on Settings › Notes and the Notes
/// tab's own page. The microphone comes first while it is not allowed: a shortcut that runs in the background cannot
/// ask for it.
struct ActionButtonSections: View {
  @Environment(\.scenePhase) private var scenePhase
  @State private var microphone = AVAudioApplication.shared.recordPermission
  @AppStorage(Settings.noteShortcutRanKey, store: Settings.shared.defaults) private var ran: Double?

  var body: some View {
    if microphone != .granted {
      Section {
        Button("Allow the microphone") { Task { await allowMicrophone() } }
          .accessibilityIdentifier("v2t.actionButton.microphone")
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
      Text("Action button")
    } footer: {
      if let ran {
        Text("Last recorded a note \(Date(timeIntervalSince1970: ran).formatted(.relative(presentation: .named)))")
          .accessibilityIdentifier("v2t.actionButton.lastRan")
      }
    }
    .onChange(of: scenePhase) { microphone = AVAudioApplication.shared.recordPermission }  // allowed in Settings meanwhile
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
