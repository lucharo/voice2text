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
        tellsHowLongAgo()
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

    static func tellsHowLongAgo() {
        let now = MenuPanelContent.date("2026-12-24T10:20:00+00:00")!
        check(MenuPanelContent.date("2026-12-24T11:20:00.123456+01:00") == now, "a date with fractions and a time zone")
        let local = DateComponents(calendar: .init(identifier: .gregorian), year: 2026, month: 12, day: 24, hour: 10, minute: 20)
        for text in ["2026-12-24T10:20:00", "2026-12-24 10:20:00.5"] {
            check(MenuPanelContent.date(text) == local.date, "a date without a time zone is local: \(text)")
        }
        check(MenuPanelContent.date("yesterday") == nil, "no date")
        check(MenuPanelContent.age(of: now.addingTimeInterval(-59), at: now) == "just now", "under a minute")
        check(MenuPanelContent.age(of: now.addingTimeInterval(-120), at: now).contains("2"), "two minutes")
        check(MenuPanelContent.age(of: now.addingTimeInterval(1), at: now) == "", "a date to come")
        check(MenuPanelContent.age(of: nil, at: now) == "", "no date, no age")
        print("ok   the last dictation says how long ago it was")
    }

    static func opensGrowsAndCloses() {
        let item = NSStatusBar.system.statusItem(withLength: 30), controller = MenuPanelController(item: item)
        var opened = 0
        controller.willOpen = { opened += 1 }
        var content = MenuPanelContent()
        content.title = "Ready"
        content.tiles = [.init(kind: .speech, value: "Parakeet v3"), .init(kind: .pill, value: "Off")]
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
        check(panel.frame.maxY == before.maxY, "it grows downwards")

        panel.cancelOperation(nil)
        check(!controller.isOpen && !panel.isVisible, "Esc closes it")
        item.button?.performClick(nil)
        check(controller.isOpen && opened == 2, "it opens again")
        item.button?.performClick(nil)
        check(!controller.isOpen, "a second click closes it")
        controller.open()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        wait("it closes when another window takes the keyboard") { !controller.isOpen }
        print("ok   opens under the icon, grows with its content, and closes")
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
