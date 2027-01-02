import AVFAudio
import SwiftUI

/// The first launch: what v2t is, the keyboard and its Full Access, the microphone and the speech download, one step a
/// screen.
/// Shown once (`Settings.aboutShown`); afterwards each step lives as a row lower on the home screen (#283).
struct OnboardingView: View {
  @EnvironmentObject var dictation: DictationService
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dynamicTypeSize) private var typeSize
  let onDone: () -> Void
  @State private var step: Step
  @State private var showingGuide = false
  private var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

  /// `start`: the welcome on the first launch; the keyboard step from the home screen's Set up.
  init(start: Step = .welcome, onDone: @escaping () -> Void) {
    self.onDone = onDone
    _step = State(initialValue: start)
  }
  @State private var keyboardSeen = Settings.shared.keyboardFullAccessSeen
  @State private var tryText = ""

  @State private var keyboardAdded = KeyboardSetup.isAdded() == true
  @State private var microphone = AVAudioApplication.shared.recordPermission

  enum Step { case welcome, keyboard, microphone, speech }

  /// The step after `step`, or nil when setup is over. No microphone or download where dictation is not supported,
  /// nor once each is done.
  nonisolated static func following(_ step: Step, dictates: Bool, microphone: AVAudioApplication.recordPermission, speechReady: Bool) -> Step? {
    switch step {
    case .welcome: .keyboard
    case .keyboard where dictates && microphone != .granted: .microphone
    case .keyboard, .microphone: dictates && !speechReady ? .speech : nil
    case .speech: nil
    }
  }

  var body: some View {
    Group {
      if showingGuide {
        KeyboardGuide { showingGuide = false; next() }
      } else {
        setup
      }
    }
    .onChange(of: scenePhase) {
      guard scenePhase == .active else { return }
      keyboardSeen = KeyboardSetup.fullAccessSeen()
      keyboardAdded = KeyboardSetup.isAdded() == true
      microphone = AVAudioApplication.shared.recordPermission
    }
  }

  @ViewBuilder private var setup: some View {
    let device = dictation.recommendation.deviceName
    // A two-line Open Settings button can cover the instructions on a small phone.
    let scrollButton = phone && step == .keyboard && typeSize.isAccessibilitySize
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Spacer()
        // no way round iOS's own alert: App Review turns down a screen before it that offers one (guideline 5.1.1)
        if step != .welcome, step != .microphone || microphone == .denied {
          Button("Skip") { next() }.accessibilityIdentifier("v2t.onboarding.skip")
        }
      }
      .padding(.horizontal, 16).frame(minHeight: 44)
      ScrollView {
        VStack(alignment: .leading, spacing: 24) {
          switch step {
          case .welcome: welcome(device)
          case .keyboard:
            if phone { phoneKeyboard } else { keyboard }
          case .microphone: microphoneStep(device)
          case .speech: speech(device)
          }
          if scrollButton { mainButton.padding(.bottom, 12) }
        }
        .padding(.horizontal, 24).padding(.top, 16)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity)
      }
      .scrollDismissesKeyboard(.interactively)
    }
    .safeAreaInset(edge: .bottom) {
      if !scrollButton {
        mainButton.padding(.horizontal, 24).padding(.vertical, 12)
          .background(phone ? Color(.systemBackground) : Color.clear)
      }
    }
    .background(Color(.systemBackground))
    .animation(.default, value: step)
    .onChange(of: tryText) { keyboardSeen = Settings.shared.keyboardFullAccessSeen }
    // switching to v2t with the globe key changes no text and no scene: the keyboard only records that it opened
    .task(id: step) {
      while step == .keyboard && keyboardSeen == nil && !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        keyboardSeen = Settings.shared.keyboardFullAccessSeen
      }
    }
  }

  private func title(_ text: String) -> some View {
    Text(text).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader).accessibilityIdentifier("v2t.onboarding.title")
  }

  @ViewBuilder private func welcome(_ device: String) -> some View {
    title("A great keyboard that also listens")
    AboutPoint(symbol: "keyboard", title: "Type as on Apple's keyboard",
               detail: "Swipe, autocorrect and suggestions, in English, Spanish and French.")
    AboutPoint(symbol: "lock.shield", title: "Speech stays on this \(device)",
               detail: "Dictation runs offline. Audio never leaves it.")
    AboutPoint(symbol: "bolt", title: "Text as soon as you stop",
               detail: "v2t transcribes while you talk, so a long dictation is as quick as a short one.")
  }

  @ViewBuilder private var phoneKeyboard: some View {
    if keyboardSeen != nil {
      title("The v2t keyboard is on")
      Label("Full Access is on", systemImage: "checkmark.circle.fill").accessibilityIdentifier("v2t.onboarding.keyboardOn")
    } else {
      title(keyboardAdded ? "Check Full Access" : "Add the keyboard")
      Label("Settings › Keyboards", systemImage: "gearshape").font(.headline)
      let instruction = keyboardAdded ? "Check that Allow Full Access is on." : "Turn on v2t, then Allow Full Access."
      if typeSize.isAccessibilitySize {
        Text(instruction)
      } else {
        // Show the target state in Settings, not interactive switches for permissions the app cannot grant.
        VStack(spacing: 8) {
          if !keyboardAdded {
            Toggle("v2t", isOn: .constant(true)).padding(.horizontal, 16).frame(minHeight: 52)
              .background(.background, in: Capsule())
            Image(systemName: "arrow.down").foregroundStyle(.secondary)
          }
          Image("guide-access").resizable().scaledToFit().clipShape(Capsule())
        }
        .padding(12).background(Color(.systemGroupedBackground), in: .rect(cornerRadius: 24))
        .allowsHitTesting(false).accessibilityElement(children: .ignore).accessibilityLabel(instruction)
      }
      DisclosureGroup("Why Full Access?") {
        Text("The keyboard asks v2t to dictate. Audio stays on this iPhone. The keyboard never sends what you type anywhere. Saved dictionary words sync through iCloud.")
          .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 8)
      }.frame(minHeight: 44)
      Label("Back in v2t", systemImage: "arrow.uturn.backward").font(.headline)
    }
    HStack(spacing: 12) {
      Image(systemName: "globe").font(.title2).accessibilityHidden(true)
      TextField("Switch to v2t here", text: $tryText, prompt: typeSize.isAccessibilitySize ? Text("Try") : nil, axis: .vertical)
        .lineLimit(1...4).accessibilityHint("Hold the globe key and choose v2t.").accessibilityIdentifier("v2t.onboarding.try")
    }.padding(16).background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16))
    if keyboardSeen == nil {
      Text("Hold the globe key and choose v2t.").font(.subheadline).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private var keyboard: some View {
    title("Add the keyboard")
    VStack(alignment: .leading, spacing: 16) {
      StepLine(number: 1, text: "Open Settings, then Keyboards.")
      StepLine(number: 2, text: "Turn on v2t, then Allow Full Access.")
      StepLine(number: 3, text: "Come back and switch to v2t below with the globe key.")
    }
    Text("Full Access lets the keyboard ask v2t to dictate. The keyboard never sends what you type anywhere; words you keep in the dictionary sync through your iCloud.")
      .font(.subheadline).foregroundStyle(.secondary)
    Text("To hide Apple's own mic button below the keyboard, turn off Enable Dictation in Settings › General › Keyboard.")
      .font(.footnote).foregroundStyle(.secondary)
      .accessibilityIdentifier("v2t.onboarding.dictationTip")
    TextField("Switch to v2t here", text: $tryText, axis: .vertical)
      .lineLimit(2...4).padding(12)
      .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
      .accessibilityIdentifier("v2t.onboarding.try")
    if keyboardSeen != nil {
      Label("The v2t keyboard is on", systemImage: "checkmark.circle.fill").font(.headline)
        .accessibilityIdentifier("v2t.onboarding.keyboardOn")
    } else if keyboardAdded {
      Label("v2t is added. Allow Full Access, then switch to it here.", systemImage: "circle.lefthalf.filled").font(.headline)
        .accessibilityIdentifier("v2t.onboarding.keyboardAdded")
    }
  }

  @ViewBuilder private func microphoneStep(_ device: String) -> some View {
    title("Turn on the microphone")
    Text("v2t keeps only what you say between starting a dictation and tapping ✓. Audio never leaves this \(device).")
      .font(.body).foregroundStyle(.secondary)
    switch microphone {
    case .granted: Label("The microphone is on", systemImage: "checkmark.circle.fill").font(.headline)
    case .denied:
      Label("The microphone is off", systemImage: "mic.slash").font(.headline)
      Text("Open Settings and turn on Microphone for v2t.").font(.subheadline).foregroundStyle(.secondary)
    default: EmptyView()
    }
  }

  @ViewBuilder private func speech(_ device: String) -> some View {
    title("Download speech")
    Text("v2t picks the best speech model for this \(device) and keeps it up to date. \(dictation.recommendation.downloadMB) MB, once; then dictation works offline.")
      .font(.body).foregroundStyle(.secondary)
    switch dictation.engineState {
    case .downloading(let p):
      ProgressView(value: p) { Text("Downloading \(Int(p * 100))%").font(.subheadline) }
    case .loading:
      ProgressView { Text("Preparing it for this \(device)…").font(.subheadline) }
    case .failed(let e):
      Text(e).font(.subheadline).foregroundStyle(.red)
    case .ready:
      Label("Ready to dictate", systemImage: "checkmark.circle.fill").font(.headline)
    case .notDownloaded:
      Text("Typing works without it.").font(.subheadline).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private var mainButton: some View {
    switch step {
    case .welcome:
      wide("Continue") {
        if phone && dictation.recommendation.tier != .notSupported { showingGuide = true } else { next() }
      }
    case .keyboard:
      if keyboardSeen == nil {
        wide("Open Settings") { openAppSettings() }
      } else {
        wide("Continue") { next() }
      }
    case .microphone:
      wide(microphone == .denied ? "Open Settings" : "Continue") {
        Task {
          microphone = await allowMicrophone()
          if step == .microphone, microphone == .granted { next() }  // once, however often it was tapped
        }
      }
    case .speech:
      if dictation.engineState == .ready || dictation.modelOnDevice && !dictation.engineState.isPreparing && !dictation.engineState.isFailed {
        wide("Done") { onDone() }
      } else {
        wide(dictation.engineState.isFailed ? "Try again" : "Download · \(dictation.recommendation.downloadMB) MB") {
          Task { await dictation.prepareModel() }
        }
        .disabled(dictation.engineState.isPreparing)
      }
    }
  }

  private func next() {
    if let following = Self.following(step, dictates: dictation.recommendation.tier != .notSupported, microphone: microphone,
                                      speechReady: dictation.engineState == .ready) { step = following } else { onDone() }
  }

  private func wide(_ label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { Text(label).frame(maxWidth: .infinity) }
      .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
      .frame(maxWidth: 400).frame(maxWidth: .infinity)
      .accessibilityIdentifier("v2t.onboarding.next")
  }
}

/// v2t's own page in iOS Settings, where its keyboard, Full Access and microphone are turned on.
@MainActor func openAppSettings() {
  if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
}

/// Asks for the microphone. iOS asks once; after a no, only Settings can change it.
@MainActor func allowMicrophone() async -> AVAudioApplication.recordPermission {
  if AVAudioApplication.shared.recordPermission == .denied { openAppSettings() }
  else { _ = await AVAudioApplication.requestRecordPermission() }
  return AVAudioApplication.shared.recordPermission
}

struct OpenSettingsButton: View {
  var body: some View { Button("Open Settings") { openAppSettings() } }
}

/// A numbered instruction: the number in a circle, then the words.
struct StepLine: View {
  let number: Int, text: LocalizedStringKey
  var body: some View {
    Label { Text(text) } icon: { Image(systemName: "\(number).circle") }
      .font(.body)
  }
}
