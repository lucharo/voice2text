import UIKit

/// Option C for #382: the bar's person button lists the My details entries that fit the field over the keys; a tap
/// fills the field, ✕ brings the keys back.
final class DetailsPanel: UIView {
  var onPick: ((Int) -> Void)?
  var onClose: (() -> Void)?
  private let stack = UIStackView()

  init(values: [String]) {
    super.init(frame: .zero)
    let header = UILabel()
    header.text = "My details"
    header.font = .systemFont(ofSize: 13, weight: .semibold)
    header.textColor = .secondaryLabel
    let close = UIButton(type: .system)
    close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)), for: .normal)
    close.tintColor = .secondaryLabel
    close.accessibilityLabel = "Close"
    close.accessibilityIdentifier = "v2t.details.close"
    close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
    let top = UIStackView(arrangedSubviews: [header, UIView(), close])
    top.axis = .horizontal
    stack.axis = .vertical
    stack.spacing = 6
    stack.addArrangedSubview(top)
    for (i, value) in values.enumerated() {
      var c = UIButton.Configuration.gray()
      c.cornerStyle = .large
      c.image = UIImage(systemName: "person.crop.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15))
      c.imagePadding = 10
      c.baseForegroundColor = .label
      c.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
      var t = AttributeContainer()
      t.font = UIFont.systemFont(ofSize: 17)
      c.attributedTitle = AttributedString(value, attributes: t)
      c.titleLineBreakMode = .byTruncatingMiddle
      let b = UIButton(configuration: c)
      b.contentHorizontalAlignment = .leading
      b.accessibilityIdentifier = "v2t.detail.\(i)"
      b.addAction(UIAction { [weak self] _ in self?.onPick?(i) }, for: .touchUpInside)
      stack.addArrangedSubview(b)
    }
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
    ])
    accessibilityIdentifier = "v2t.details.panel"
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
