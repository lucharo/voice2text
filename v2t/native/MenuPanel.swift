import AppKit
import SwiftUI

// The menu-bar menu: a panel of tiles, as Control Centre is one. It shows what is chosen; a tile opens the
// NSMenu that changes it. What it shows is a value (`MenuPanelContent`), which the menu app builds anew on every change.

struct MenuPanelContent: Equatable {
    /// Something that needs a click: a missing permission, an update, a microphone that hears nothing.
    struct Notice: Equatable, Identifiable {
        var title: String, detail = "", symbol = "exclamationmark.triangle", help = ""
        /// Nil for one that only informs.
        var action: Selector?
        var id: String { title }
    }

    struct Tile: Equatable, Identifiable {
        enum Kind: String { case speech, cleanup, microphone, pill }
        let kind: Kind
        /// What is in use, with all the picker says of it: "Parakeet v3 · Core ML".
        var name: String
        var id: Kind { kind }
        /// The name as short as a tile needs it: "Parakeet v3"; "MacBook Pro" for a "MacBook Pro Microphone".
        var value: String {
            let end = [" · ", " ("].compactMap { name.range(of: $0)?.lowerBound }.min() ?? name.endIndex
            let short = String(name[..<end])
            return kind == .microphone && short.hasSuffix(" Microphone") ? String(short.dropLast(" Microphone".count)) : short
        }
        var title: String {
            switch kind {
            case .speech: "Speech"
            case .cleanup: "Cleanup"
            case .microphone: "Microphone"
            case .pill: "Pill"
            }
        }
        var symbol: String {
            switch kind {
            case .speech: "waveform"
            case .cleanup: "sparkles"
            case .microphone: "mic.fill"
            case .pill: "capsule.fill"
            }
        }
    }

    struct Dictation: Equatable {
        /// `when` as the recent dictations have it: "4 min", "Yesterday".
        var text: String, when: String
    }

    var title = "", detail = ""
    /// The state's symbol, in place of the app's icon while v2t is not simply ready.
    var symbol: String?
    var isOn = false, canSwitch = true, showsSwitch = true
    var notices: [Notice] = []
    var last: Dictation?
    var tiles: [Tile] = []

    /// The header for a state as the menu-bar icon's tooltip words it: "Ready · speech model loading…" on two lines, and
    /// what to do next where the state says nothing more.
    mutating func describe(_ state: String, phase: String, symbol: String, hotkey: String) {
        let parts = state.components(separatedBy: " · ")
        title = parts[0]
        self.symbol = phase == "idle" ? nil : symbol
        if parts.count > 1 {
            let rest = parts.dropFirst().joined(separator: " · ")
            detail = rest.prefix(1).uppercased() + rest.dropFirst()
        } else {
            detail = switch phase {
            case "idle": "Hold \(hotkey) to dictate"
            case "off": "Turn on to dictate"
            default: ""
            }
        }
    }
}

final class MenuPanelModel: ObservableObject {
    enum Place { case history, dictionary, settings }

    @Published var content = MenuPanelContent()
    @Published var hasCopied = false
    var perform: (Selector) -> Void = { _ in }
    var switchOn: (Bool) -> Void = { _ in }
    var copyLast: () -> Void = {}
    var open: (Place) -> Void = { _ in }
    /// Shows a tile's or More's menu under the control's frame, in the panel's coordinates (origin top left).
    var showMenu: (MenuPanelContent.Tile.Kind?, CGRect) -> Void = { _, _ in }
    /// Once the view has taken in new `content`: until then it still measures as the old one.
    var didTakeContent: () -> Void = {}

    func copy() {
        copyLast()
        hasCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.hasCopied = false }
    }
}

struct MenuPanelView: View {
    @ObservedObject var model: MenuPanelModel
    static let width: CGFloat = 340
    /// Read from the app's own file: `NSApp.applicationIconImage` asks macOS's icon service, and while that does not
    /// answer the menu is frozen.
    private static let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:))

    var body: some View {
        let content = model.content
        VStack(spacing: 8) {
            header(content)
            ForEach(content.notices) { NoticeCard(notice: $0, perform: model.perform) }
            if let last = content.last { lastDictation(last) }
            // two by two; HStacks rather than a grid, so an odd last one is as wide as the panel
            ForEach(Array(stride(from: 0, to: content.tiles.count, by: 2)), id: \.self) { start in
                HStack(spacing: 8) {
                    ForEach(content.tiles[start..<min(start + 2, content.tiles.count)]) { tile in
                        MenuAnchor { frame in
                            Button { model.showMenu(tile.kind, frame()) } label: { TileLabel(tile: tile) }
                                .buttonStyle(CardStyle())
                                .accessibilityLabel("\(tile.title), \(tile.name)")
                                .help(tile.name)
                        }
                    }
                }
            }
            HStack(spacing: 4) {
                place("clock", "History") { model.open(.history) }
                place("character.book.closed", "Dictionary") { model.open(.dictionary) }
                place("gearshape", "Settings") { model.open(.settings) }
                MenuAnchor { frame in place("ellipsis.circle", "More") { model.showMenu(nil, frame()) } }
            }
        }
        .padding(10)
        .frame(width: Self.width)
        .coordinateSpace(name: MenuAnchor<EmptyView>.space)
        .onChange(of: content) { _ in model.didTakeContent() }
    }

    private func header(_ content: MenuPanelContent) -> some View {
        HStack(spacing: 10) {
            if content.symbol == nil, let icon = Self.icon {
                Image(nsImage: icon).resizable().frame(width: 34, height: 34)
            } else {
                SymbolSquare(symbol: content.symbol ?? "waveform", side: 32)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(content.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                if !content.detail.isEmpty {
                    Text(content.detail).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if content.showsSwitch {
                Toggle("Voice2Text", isOn: Binding(get: { content.isOn }, set: { model.switchOn($0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small).disabled(!content.canSwitch)
            }
        }
        .padding(11)
        .background(Card())
    }

    private func lastDictation(_ last: MenuPanelContent.Dictation) -> some View {
        Button(action: model.copy) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.hasCopied ? "Copied" : last.when.isEmpty ? "Last dictation" : "Last dictation · \(last.when)")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(last.text).font(.system(size: 13)).lineLimit(2).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                SymbolSquare(symbol: model.hasCopied ? "checkmark" : "doc.on.doc", side: 28)
            }
            .padding(11)
        }
        .buttonStyle(CardStyle())
        .help("Click to copy (⌘C)")
        .accessibilityLabel("Copy the last dictation: \(last.text)")
    }

    private func place(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 15)).frame(height: 18)
                Text(title).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .buttonStyle(CardStyle(isPlain: true))
    }
}

/// Gives its content a way to ask where it is in the panel.
private struct MenuAnchor<Content: View>: View {
    static var space: String { "menu panel" }
    @ViewBuilder let content: (@escaping () -> CGRect) -> Content
    @State private var frame = CGRect.zero

    var body: some View {
        content { frame }.background(GeometryReader { proxy in
            let now = proxy.frame(in: .named(Self.space))
            Color.clear.onAppear { frame = now }.onChange(of: now) { frame = $0 }
        })
    }
}

private struct Card: View {
    var strength = 0.06
    var body: some View { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(strength)) }
}

/// A card that darkens under the pointer, and more while pressed.
private struct CardStyle: ButtonStyle {
    /// No card until the pointer is there.
    var isPlain = false

    func makeBody(configuration: Configuration) -> some View { Hoverable(configuration: configuration, isPlain: isPlain) }

    private struct Hoverable: View {
        let configuration: Configuration, isPlain: Bool
        @State private var isUnderPointer = false

        var body: some View {
            configuration.label
                .background(Card(strength: configuration.isPressed ? 0.18 : isUnderPointer ? 0.12 : isPlain ? 0 : 0.06))
                .contentShape(Rectangle())
                .onHover { isUnderPointer = $0 }
        }
    }
}

private struct SymbolSquare: View {
    let symbol: String, side: CGFloat
    var body: some View {
        Image(systemName: symbol).font(.system(size: side * 0.46, weight: .medium)).frame(width: side, height: side)
            .background(RoundedRectangle(cornerRadius: side * 0.3, style: .continuous).fill(Color.primary.opacity(0.09)))
    }
}

private struct TileLabel: View {
    let tile: MenuPanelContent.Tile
    var body: some View {
        HStack(spacing: 8) {
            SymbolSquare(symbol: tile.symbol, side: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(tile.title).font(.system(size: 11)).foregroundStyle(.secondary)
                Text(tile.value).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
    }
}

private struct NoticeCard: View {
    let notice: MenuPanelContent.Notice, perform: (Selector) -> Void

    var body: some View {
        if let action = notice.action {
            Button { perform(action) } label: { label }.buttonStyle(CardStyle()).help(notice.help)
        } else {
            label.background(Card()).help(notice.help)
        }
    }

    private var label: some View {
        HStack(spacing: 9) {
            SymbolSquare(symbol: notice.symbol, side: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(notice.title).font(.system(size: 12.5, weight: .semibold))
                if !notice.detail.isEmpty { Text(notice.detail).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if notice.action != nil { Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary) }
        }
        .padding(11)
    }
}

/// The panel under the menu-bar icon. It takes the keyboard but not the front from the app in use, and goes at a click
/// elsewhere, at Esc, or when `close` is called. Taller than the screen, it scrolls.
final class MenuPanelController {
    let model = MenuPanelModel()
    /// Before it shows.
    var willOpen: () -> Void = {}
    /// Asked as it opens. False while a dictation is on its way: the ⌘V that pastes goes to whoever has the keyboard.
    var takesKeyboard: () -> Bool = { true }
    /// The menu whose key equivalents work while the panel has the keyboard.
    var shortcuts: () -> NSMenu? = { nil }

    private let item: NSStatusItem
    private lazy var host = PanelHost(rootView: MenuPanelView(model: model))
    private let scroll = NSScrollView()
    private lazy var panel = makePanel()
    private var monitors: [Any] = [], keyObserver: NSObjectProtocol?
    private(set) var isOpen = false

    init(item: NSStatusItem) {
        self.item = item
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        model.didTakeContent = { [weak self] in
            DispatchQueue.main.async { if self?.isOpen == true { self?.place() } }  // not from within SwiftUI's own update
        }
    }

    @objc private func toggle() { isOpen ? close() : open() }

    func show(_ content: MenuPanelContent) {
        guard model.content != content else { return }
        model.content = content
    }

    func open() {
        willOpen()
        isOpen = true
        place()
        panel.takesKeyboard = takesKeyboard()
        panel.orderFrontRegardless()
        if panel.takesKeyboard { panel.makeKey() }
        DispatchQueue.main.async { [item] in item.button?.highlight(true) }  // the click's own end takes the highlight away
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in self?.close() },
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
                guard let self else { return event }
                // the icon's own click closes it, and a tile's menu is a window of its own
                if event.window !== panel, event.window !== item.button?.window, event.window?.level != .popUpMenu { close() }
                return event
            },
        ].compactMap { $0 }
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) {
            [weak self] _ in self?.close()
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        keyObserver.map(NotificationCenter.default.removeObserver)
        keyObserver = nil
        item.button?.highlight(false)
        panel.orderOut(nil)
    }

    /// `menu` under a control of the panel.
    func pop(_ menu: NSMenu, under frame: CGRect) {
        menu.minimumWidth = frame.width
        menu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: host.isFlipped ? frame.maxY + 4 : host.bounds.height - frame.maxY - 4), in: host)
    }

    private func place() {
        guard let button = item.button, let window = button.window else { return }
        let size = host.fittingSize, icon = window.convertToScreen(button.convert(button.bounds, to: nil))
        // Once open it only grows downwards: macOS can take the icon out of the menu bar for a moment
        let opened = panel.isVisible
        let screen = ((opened ? panel.screen : window.screen) ?? NSScreen.main)?.visibleFrame ?? .zero
        let left = opened ? panel.frame.minX : icon.midX - size.width / 2
        let top = opened ? panel.frame.maxY : icon.minY - 6
        let x = min(max(left, screen.minX + 8), screen.maxX - size.width - 8)
        let height = min(size.height, screen.height - 8)
        // on the screen whatever: an icon not yet placed in the menu bar is at the bottom of it
        let y = min(max(top - height, screen.minY + 8), screen.maxY - height)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: height), display: true)
        host.frame.size = size
        scroll.hasVerticalScroller = height < size.height
    }

    private func makePanel() -> KeyPanel {
        let panel = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.animationBehavior = .utilityWindow
        panel.setAccessibilityLabel("Voice2Text")
        panel.onEscape = { [weak self] in self?.close() }
        panel.onShortcut = { [weak self] event in
            guard let self, shortcuts()?.performKeyEquivalent(with: event) == true else { return false }
            return true
        }
        scroll.documentView = host
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .none
        panel.contentView = ground(under: scroll)
        return panel
    }

    /// The system's glass, or the menu's own material before macOS 26.
    private func ground(under view: NSView) -> NSView {
        let radius: CGFloat = 18
        #if canImport(FoundationModels)  // the macOS 26 SDK
            if #available(macOS 26.0, *) {
                let glass = NSGlassEffectView()
                glass.cornerRadius = radius
                // so grey text reads on any wallpaper; asked again when the Mac turns dark, which `withAlphaComponent` alone is not
                glass.tintColor = NSColor(name: nil) { appearance in
                    var tint = NSColor.clear
                    appearance.performAsCurrentDrawingAppearance { tint = NSColor.windowBackgroundColor.withAlphaComponent(0.4) }
                    return tint
                }
                glass.contentView = view
                return glass
            }
        #endif
        let ground = NSVisualEffectView()
        ground.material = .menu
        ground.state = .active
        ground.maskImage = NSImage(size: NSSize(width: radius * 2 + 1, height: radius * 2 + 1), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        ground.maskImage?.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        ground.maskImage?.resizingMode = .stretch
        view.autoresizingMask = [.width, .height]
        ground.addSubview(view)
        return ground
    }
}

/// Its buttons work at the first click while the panel does not have the keyboard.
private final class PanelHost: NSHostingView<MenuPanelView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class KeyPanel: NSPanel {
    var onEscape: () -> Void = {}, onShortcut: (NSEvent) -> Bool = { _ in false }
    var takesKeyboard = true
    override var canBecomeKey: Bool { takesKeyboard }
    override func cancelOperation(_ sender: Any?) { onEscape() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { onShortcut(event) || super.performKeyEquivalent(with: event) }
}
