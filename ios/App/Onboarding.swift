import SwiftUI

/// The first launch: what v2t is, the keyboard and its Full Access, and the speech download, one step a screen.
/// Shown once (`Settings.aboutShown`); afterwards each step lives as a row lower on the home screen (#283).
struct OnboardingView: View {
  @EnvironmentObject var dictation: DictationService
  @Environment(\.scenePhase) private var scenePhase
  let onDone: () -> Void
  @State private var step: Step

  /// `start`: the welcome on the first launch; the keyboard step from the home screen's Set up.
  init(start: Step = .welcome, onDone: @escaping () -> Void) {
    self.onDone = onDone
    _step = State(initialValue: start)
  }
  @State private var keyboardSeen = Settings.shared.keyboardFullAccessSeen
  @State private var tryText = ""

  enum Step { case welcome, keyboard, speech }

  var body: some View {
    let device = dictation.recommendation.deviceName
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Spacer()
        Button("Skip") { onDone() }.accessibilityIdentifier("v2t.onboarding.skip")
      }
      .padding(.horizontal, 16).frame(height: 44)
      ScrollView {
        VStack(alignment: .leading, spacing: 24) {
          switch step {
          case .welcome: welcome(device)
          case .keyboard: keyboard
          case .speech: speech(device)
          }
        }
        .padding(.horizontal, 24).padding(.top, 16)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity)
      }
      .scrollDismissesKeyboard(.interactively)
    }
    .safeAreaInset(edge: .bottom) { mainButton.padding(.horizontal, 24).padding(.vertical, 12) }
    .background(Color(.systemBackground))
    .animation(.default, value: step)
    .onChange(of: scenePhase) { if scenePhase == .active { keyboardSeen = Settings.shared.keyboardFullAccessSeen } }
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
      wide("Continue") { step = .keyboard }
    case .keyboard:
      if keyboardSeen == nil {
        wide("Open Settings") {
          if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
      } else {
        wide("Continue") { next() }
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
    // nothing to download where dictation is not supported, or once it is already here
    if dictation.recommendation.tier == .notSupported || dictation.engineState == .ready { onDone() } else { step = .speech }
  }

  private func wide(_ label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { Text(label).frame(maxWidth: .infinity) }
      .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
      .frame(maxWidth: 400).frame(maxWidth: .infinity)
      .accessibilityIdentifier("v2t.onboarding.next")
  }
}

/// A numbered instruction: the number in a circle, then the words.
struct StepLine: View {
  let number: Int, text: LocalizedStringKey
  var body: some View {
    Label { Text(text) } icon: { Image(systemName: "\(number).circle") }
      .font(.body)
  }
}
