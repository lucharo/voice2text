import UIKit

@main final class AppDelegate: UIResponder, UIApplicationDelegate {}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene else { return }
    let window = UIWindow(windowScene: scene)
    window.rootViewController = Screen()
    self.window = window
    window.makeKeyAndVisible()
  }
}

private final class Field: UITextView {
  var requested: UITextInputMode?
  override var textInputContextIdentifier: String? { nil }
  override var textInputMode: UITextInputMode? { requested ?? super.textInputMode }
}

private extension UITextInputMode {
  // primaryLanguage alone cannot distinguish an extension from Apple's keyboard.
  var modeID: String? {
    guard responds(to: NSSelectorFromString("identifier")) else { return nil }
    return value(forKey: "identifier") as? String
  }

  var kind: String {
    guard let id = modeID else { return "other" }
    if id.contains("es.luischav.v2t.keyboard") { return "v2t" }
    if primaryLanguage?.hasPrefix("en") == true && id.hasPrefix("en") { return "apple" }
    return "other"
  }
}

private final class ModeButton: UIButton {
  var readMode: (() -> String)?
  override var accessibilityValue: String? {
    get { readMode?() }
    set { super.accessibilityValue = newValue }
  }
}

private final class Screen: UIViewController {
  private let pad = Pad(), nextButton = ModeButton(frame: .zero)
  private let modes = UITextInputMode.activeInputModes
  private var field = Field(), original: UITextInputMode?, number = 0
  private var output = Data()

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    pad.isAccessibilityElement = true
    pad.accessibilityIdentifier = "pad"
    pad.accessibilityLabel = "Touch pad"
    pad.backgroundColor = .secondarySystemBackground
    nextButton.configuration = .plain()
    nextButton.readMode = { [weak self] in self?.modeName(self?.field.textInputMode) ?? "unknown" }
    let controls = UIStackView()
    controls.distribution = .fillEqually
    func button(_ button: UIButton, _ title: String, _ action: Selector) {
      button.setTitle(title, for: .normal)
      button.accessibilityIdentifier = title
      button.addTarget(self, action: action, for: .touchUpInside)
      controls.addArrangedSubview(button)
    }
    button(nextButton, "Next", #selector(begin))
    button(UIButton(type: .system), "Save", #selector(save))
    button(UIButton(type: .system), "Restore", #selector(restore))
    let stack = UIStackView(arrangedSubviews: [controls, field, pad])
    stack.axis = .vertical
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    let safe = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: safe.topAnchor), stack.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: safe.trailingAnchor), stack.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
      controls.heightAnchor.constraint(equalToConstant: 44), field.heightAnchor.constraint(equalTo: pad.heightAnchor),
    ])
    field.accessibilityIdentifier = "field"
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    field.becomeFirstResponder()
  }

  private func modeName(_ mode: UITextInputMode?) -> String {
    guard let mode else { return "unknown" }
    let index = mode.modeID.flatMap { id in modes.firstIndex { $0.modeID == id } } ?? modes.firstIndex(of: mode)
    guard let index else { return "unknown" }
    return "\(mode.kind):\(index)"
  }

  private func fresh(_ mode: UITextInputMode?) {
    guard let stack = field.superview as? UIStackView else { return }
    field.resignFirstResponder()
    field.removeFromSuperview()
    field = Field()
    field.accessibilityIdentifier = "field"
    stack.insertArrangedSubview(field, at: 1)
    field.heightAnchor.constraint(equalTo: pad.heightAnchor).isActive = true
    field.requested = mode
    field.becomeFirstResponder()
    field.requested = nil  // Now report the real mode and let the globe work.
    pad.accessibilityValue = nil
  }

  @objc private func begin() {
    guard Trial.blocks.indices.contains(number) else { return }
    if original == nil { original = field.textInputMode }
    let kind = Trial.blocks[number].keyboard
    fresh(modes.first { $0.kind == kind })
    pad.measurement = Measurement(block: number, field: field)
  }

  @objc private func save() {
    guard let measurement = pad.measurement, let original else { return }
    pad.measurement = nil
    do {
      let lines = try measurement.finish(initial: modeName(original))
      output.append(contentsOf: lines.utf8)
      try output.write(to: URL.documentsDirectory.appending(path: "timing.jsonl"), options: .atomic)
      pad.accessibilityValue = lines
      number += 1  // Until a block is saved, Next starts it again.
    } catch {
      pad.accessibilityValue = "save failed"
    }
  }

  @objc private func restore() {
    pad.measurement = nil
    if let original { fresh(original) }
  }
}
