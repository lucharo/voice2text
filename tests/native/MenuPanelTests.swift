import AppKit

/// Tests the menu-bar menu's panel (v2t/native/MenuPanel.swift): the words it shows, and how it opens, grows and closes.
@main
struct MenuPanelTests {
    static func check(_ condition: Bool, _ message: String) {
        guard !condition else { return }
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    static func wait(_ what: String, until isTrue: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !isTrue(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        check(isTrue(), "waited 5 s for: \(what)")
    }

    static func main() {
        describesTheState()
        keepsNamesShort()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        opensGrowsAndCloses()
        copies()
        print("all menu panel tests passed")
    }

    static func describesTheState() {
        let cases: [(state: String, phase: String, title: String, detail: String, symbol: String?)] = [
            ("Ready", "idle", "Ready", "Hold fn to dictate", nil),
            ("Ready · speech model loading…", "idle", "Ready", "Speech model loading…", nil),
            ("Off", "off", "Off", "Turn on to dictate", "s"),
            ("Recording… 12 words", "recording", "Recording… 12 words", "", "s"),
            ("Dictation cancelled · Undo available", "cancelled", "Dictation cancelled", "Undo available", "s"),
        ]
        for wanted in cases {
            var content = MenuPanelContent()
            content.describe(wanted.state, phase: wanted.phase, symbol: "s", hotkey: "fn")
            check(content.title == wanted.title && content.detail == wanted.detail && content.symbol == wanted.symbol,
                  "\(wanted.state): got \(content.title) / \(content.detail) / \(content.symbol ?? "the app's icon")")
        }
        print("ok   the header says what v2t does, and what to do next")
    }

    static func keepsNamesShort() {
        let cases: [(MenuPanelContent.Tile.Kind, String, String)] = [
            (.speech, "Parakeet v3 · Core ML (default)", "Parakeet v3"), (.cleanup, "Apple Intelligence (on this Mac)", "Apple Intelligence"),
            (.microphone, "MacBook Pro Microphone", "MacBook Pro"), (.microphone, "Microphone", "Microphone"), (.pill, "Off", "Off"),
        ]
        for (kind, name, short) in cases {
            let value = MenuPanelContent.Tile(kind: kind, name: name).value
            check(value == short, "\(name): got \(value)")
        }
        print("ok   a tile's name is as short as it needs")
    }

    static func opensGrowsAndCloses() {
        let item = NSStatusBar.system.statusItem(withLength: 30), controller = MenuPanelController(item: item)
        wait("the icon is in the menu bar") { (item.button?.window?.frame.minY ?? 0) > (NSScreen.main?.frame.midY ?? 0) }
        var opened = 0
        controller.willOpen = { opened += 1 }
        var content = MenuPanelContent()
        content.title = "Ready"
        content.tiles = [.init(kind: .speech, name: "Parakeet v3"), .init(kind: .pill, name: "Off")]
        controller.show(content)
        check(opened == 0 && !controller.isOpen, "it shows nothing by itself")

        item.button?.performClick(nil)
        let panel = NSApp.windows.first { $0 is NSPanel && $0.isVisible }
        check(controller.isOpen && opened == 1 && panel != nil, "a click on the icon opens it")
        guard let panel else { return }
        let before = panel.frame
        check(before.width == MenuPanelView.width && before.height > 150, "it is as big as its content: \(before)")
        check(NSScreen.screens.contains { $0.frame.contains(before) }, "it is on the screen: \(before)")

        content.notices = [.init(title: "Allow the microphone", detail: "Click to grant", action: #selector(NSObject.description))]
        controller.show(content)
        wait("it makes room for a notice") { panel.frame.height > before.height + 30 }
        check(panel.frame.maxY == before.maxY, "it grows downwards: \(before) to \(panel.frame)")

        let grown = panel.frame
        item.button?.window?.setFrameOrigin(NSPoint(x: 0, y: -30))  // where macOS keeps an icon it is not showing
        check(item.button?.window?.frame.maxY == 0, "the icon is off the screen")
        content.notices.append(.init(title: "Allow Accessibility", detail: "Click to grant", action: #selector(NSObject.description)))
        controller.show(content)
        wait("it makes room for another notice") { panel.frame.height > grown.height + 30 }
        check(panel.frame.maxY == grown.maxY && panel.frame.minX == grown.minX,
              "it stays where it is while the icon is off the screen: \(grown) to \(panel.frame)")

        panel.cancelOperation(nil)
        check(!controller.isOpen && !panel.isVisible, "Esc closes it")
        item.button?.performClick(nil)
        check(controller.isOpen && opened == 2, "it opens again")
        item.button?.performClick(nil)
        check(!controller.isOpen, "a second click closes it")
        controller.open()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        wait("it closes when another window takes the keyboard") { !controller.isOpen }
        controller.close()

        controller.takesKeyboard = { false }
        controller.open()
        check(panel.isVisible && !panel.canBecomeKey, "while a dictation is on its way it shows without the keyboard, which the paste needs")
        controller.close()
        controller.takesKeyboard = { true }
        controller.open()
        check(panel.isVisible && panel.canBecomeKey, "and takes it the next time")

        content.notices = (1...30).map { .init(title: "Notice \($0)", detail: "Click", action: #selector(NSObject.description)) }
        controller.show(content)
        let screen = (panel.screen ?? NSScreen.main)!.visibleFrame
        wait("it is no taller than the screen") { panel.frame.height > before.height * 2 && screen.contains(panel.frame) }
        let scroll = find(NSScrollView.self, in: panel.contentView!)
        check((scroll?.documentView?.frame.height ?? 0) > screen.height && scroll?.hasVerticalScroller == true, "and scrolls to the rest")
        controller.close()
        print("ok   opens under the icon, grows with its content, and closes")
    }

    static func find<V: NSView>(_ kind: V.Type, in view: NSView) -> V? {
        view as? V ?? view.subviews.lazy.compactMap { find(kind, in: $0) }.first
    }

    static func copies() {
        let model = MenuPanelModel()
        var copies = 0
        model.copyLast = { copies += 1 }
        model.copy()
        check(copies == 1 && model.hasCopied, "it says that it copied")
        wait("it offers to copy again") { !model.hasCopied }
        print("ok   copies the last dictation and says so")
    }
}
