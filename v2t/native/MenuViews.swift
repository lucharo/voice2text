import AppKit

// The menu's hand-drawn rows. On macOS 27 a menu row's own image does not draw in a
// status-item menu, so the symbols live in these views instead.

/// The first row: a round badge with the state's symbol, the app's name over what v2t is
/// doing, and a switch on the right that starts and stops it, as Tailscale's header does.
final class MenuHeaderView: NSView {
    private let badge = NSImageView()
    private let tint: NSColor

    init(title: String, subtitle: String, glyph: String, tint: NSColor?, on: Bool, switchEnabled: Bool,
         target: AnyObject, action: Selector) {
        self.tint = tint ?? .controlAccentColor
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 52))
        autoresizingMask = [.width]
        let name = NSTextField(labelWithString: title)
        name.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let state = NSTextField(labelWithString: subtitle)
        state.font = .menuFont(ofSize: 11)
        state.textColor = .secondaryLabelColor
        state.lineBreakMode = .byTruncatingTail
        state.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let labels = NSStackView(views: [name, state])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        let toggle = NSSwitch()
        toggle.state = on ? .on : .off
        toggle.isEnabled = switchEnabled
        toggle.controlSize = .small
        toggle.target = target
        toggle.action = action
        toggle.setAccessibilityLabel(on ? "Stop v2t" : "Start v2t")
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 16
        badge.image = NSImage(systemSymbolName: glyph, accessibilityDescription: subtitle)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        badge.contentTintColor = self.tint
        badge.translatesAutoresizingMaskIntoConstraints = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [badge, labels, spacer, toggle])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 32),
            badge.heightAnchor.constraint(equalToConstant: 32),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    // A layer's colour is fixed when set, so it is set as the row joins the menu's
    // window and again whenever light or dark changes.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateFill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    private func updateFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            badge.layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor
        }
    }
}

/// A row of square buttons, each a symbol over a word, for the places opened most.
final class MenuTilesView: NSView {
    private let actions: [Selector]
    private weak var target: AnyObject?

    init(tiles: [(symbol: String, title: String, action: Selector)], target: AnyObject) {
        actions = tiles.map(\.action)
        self.target = target
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 62))
        autoresizingMask = [.width]
        let buttons = tiles.enumerated().map { index, tile in
            let button = MenuTileButton(title: tile.title, symbol: tile.symbol, target: self, action: #selector(pressed(_:)))
            button.tag = index
            return button
        }
        let stack = NSStackView(views: buttons)
        stack.distribution = .fillEqually
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// Closes the menu, then runs the tile's action once tracking has ended.
    @objc private func pressed(_ sender: NSButton) {
        enclosingMenuItem?.menu?.cancelTracking()
        let action = actions[sender.tag]
        DispatchQueue.main.async { [weak target] in _ = target?.perform(action) }
    }
}

/// One tile: a rounded square that darkens under the pointer, as a menu row highlights.
final class MenuTileButton: NSButton {
    private var hovered = false { didSet { updateFill() } }

    init(title: String, symbol: String, target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        self.title = title
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        imagePosition = .imageAbove
        isBordered = false
        font = .menuFont(ofSize: 10)
        self.target = target
        self.action = action
        wantsLayer = true
        layer?.cornerRadius = 10
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateFill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    private func updateFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(hovered ? 0.16 : 0.07).cgColor
        }
    }
}

/// The menu-bar icon with a small arrow in its lower right, as Tailscale marks an update.
func badgedForUpdate(_ base: NSImage) -> NSImage {
    let size = base.size
    let image = NSImage(size: size, flipped: false) { rect in
        base.draw(in: rect)
        let diameter = size.height * 0.62
        let badge = NSRect(x: size.width - diameter + 1, y: -1, width: diameter, height: diameter)
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSBezierPath(ovalIn: badge.insetBy(dx: -1.5, dy: -1.5)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: nil)?.draw(in: badge)
        return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Update available"
    return image
}

/// Clickable near-silent microphone warning card under the menu header (#26).
/// Carries a ⚠︎ symbol and plain words inside a bordered card (never colour alone)
/// and opens System Settings → Sound → Input when clicked.
final class MenuWarningView: NSView {
    private let card = NSView()
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField?
    private weak var target: AnyObject?
    private let action: Selector
    private var hovered = false { didSet { updateFill() } }

    init(message: String, detail: String, target: AnyObject, action: Selector, width: CGFloat = 280) {
        self.target = target
        self.action = action
        let horizontalInset: CGFloat = 14
        let cardPaddingX: CGFloat = 10
        let cardPaddingY: CGFloat = 8
        let textWidth = max(120, width - horizontalInset * 2 - cardPaddingX * 2)
        let headlineFont = NSFont.menuFont(ofSize: 12)
        let detailFont = NSFont.menuFont(ofSize: 11)
        let headlineText = "⚠︎ \(message)"

        let title = NSTextField(wrappingLabelWithString: headlineText)
        title.font = headlineFont
        title.textColor = .labelColor
        title.preferredMaxLayoutWidth = textWidth
        title.maximumNumberOfLines = 0
        title.setContentCompressionResistancePriority(.required, for: .vertical)
        self.titleLabel = title

        let sub: NSTextField?
        if !detail.isEmpty {
            let field = NSTextField(wrappingLabelWithString: detail)
            field.font = detailFont
            field.textColor = .secondaryLabelColor
            field.preferredMaxLayoutWidth = textWidth
            field.maximumNumberOfLines = 0
            field.setContentCompressionResistancePriority(.required, for: .vertical)
            sub = field
        } else {
            sub = nil
        }
        self.detailLabel = sub

        let titleSize = title.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude))
        let detailSize = sub?.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude)) ?? .zero
        let contentHeight = ceil(titleSize.height) + (sub == nil ? 0 : 4 + ceil(detailSize.height))
        let totalHeight = 4 + cardPaddingY * 2 + contentHeight + 4

        super.init(frame: NSRect(x: 0, y: 0, width: width, height: max(54, totalHeight)))
        autoresizingMask = [.width]

        card.wantsLayer = true
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        var stackViews: [NSView] = [title]
        if let sub { stackViews.append(sub) }
        let stack = NSStackView(views: stackViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalInset),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalInset),
            card.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: cardPaddingX),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -cardPaddingX),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: cardPaddingY),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -cardPaddingY),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(detail.isEmpty ? headlineText : "\(headlineText). \(detail)")
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        fireAction()
        return true
    }

    override func layout() {
        super.layout()
        let contentWidth = max(120, bounds.width - 48)
        if titleLabel.preferredMaxLayoutWidth != contentWidth {
            titleLabel.preferredMaxLayoutWidth = contentWidth
            detailLabel?.preferredMaxLayoutWidth = contentWidth
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        fireAction()
    }

    func triggerClickForTesting() {
        fireAction()
    }

    private func fireAction() {
        enclosingMenuItem?.menu?.cancelTracking()
        let action = self.action
        DispatchQueue.main.async { [weak target] in _ = target?.perform(action) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateFill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    private func updateFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            card.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(hovered ? 0.24 : 0.14).cgColor
            card.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.40).cgColor
        }
    }
}
