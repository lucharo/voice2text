import AppKit
import SwiftUI

// Preview harness (tests/native/preview, never shipped): renders the menu app's real window views
// (AppWindow.swift) and the real dictation pill (PillView, from Voice2Text.swift) offscreen at 2x, fed with a
// copy of a user's config and history, so the app's look can be checked without running a second copy of
// Voice2Text (whose bundle ID would take the installed app's Microphone and Accessibility grants).
// Windows are ordered in 20,000 pt off every screen and the process never activates: nothing shows, and nothing
// moves the pointer or the focus. A window is captured from the window server (its own windows need no Screen
// Recording grant), at the screen's own scale; the pill is drawn at 2x.
//
//   tests/native/preview/preview.zsh OUT_DIR       (see that script for the data it reads)

@main
struct WindowPreview {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)  // no Dock icon; never activated, so the focus stays where it is
        let arguments = CommandLine.arguments
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        let out = URL(fileURLWithPath: value("--out") ?? ".")
        let data = URL(fileURLWithPath: value("--data") ?? ".")
        let only = value("--only")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let shots = Shots(out: out, data: data)
        for appearance in ["light", "dark"] {
            shots.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)!
            for shot in shots.all where only == nil || shot.name.contains(only!) {
                shot.render("\(shot.name)-\(appearance)")
            }
        }
    }
}

/// A window that stays where it is put, off every screen.
final class OffscreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
struct Shot {
    let name: String
    let render: (String) -> Void
}

@MainActor
final class Shots {
    let out: URL
    let data: URL
    var appearance = NSAppearance(named: .aqua)!

    init(out: URL, data: URL) {
        self.out = out
        self.data = data
    }

    var all: [Shot] {
        var list: [Shot] = []
        for section in WindowSection.allCases {
            list.append(Shot(name: "window-\(section.rawValue)") { self.window(section: section, file: $0) })
        }
        for step in OnboardingStep.allCases {
            list.append(Shot(name: "onboarding-\(step.number)") { self.window(onboarding: step, file: $0) })
        }
        for (name, phase) in [("recording", "recording"), ("words", "recording"), ("loading", "transcribing"),
                              ("transcribing", "transcribing"),
                              ("cleaning", "cleaning"), ("cancelled", "cancelled"), ("ready", "status")] {
            list.append(Shot(name: "pill-\(name)") { self.pill(name: name, phase: phase, file: $0) })
        }
        return list
    }

    // MARK: Data

    func state(phase: String = "idle") -> AppState {
        let state = AppState()
        let json = (try? Data(contentsOf: data.appendingPathComponent("config.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let settings = json["settings"] as? [String: Any] ?? [:]
        let models = json["models"] as? [String: Any] ?? [:]
        // as Voice2TextMenu.syncAppState maps `v2t config --json`
        state.phase = phase
        state.microphone = true
        state.accessibility = true
        state.startAtLogin = true
        state.cleanupEnabled = settings["cleanup.enabled"] as? Bool ?? true
        state.cleanupPerApp = settings["cleanup.per_app"] as? Bool ?? true
        state.cleanupEngine = settings["cleanup.engine"] as? String ?? ""
        state.cleanupModel = settings["cleanup.model"] as? String ?? ""
        state.hotkey = settings["hotkey.key"] as? String ?? "fn"
        state.speech = (models["transcription"] as? [[String: Any]] ?? []).map(ModelRow.init)
        state.cleanup = (models["cleanup"] as? [[String: Any]] ?? []).map(ModelRow.init)
        state.cleanupCustom = models["cleanup_custom"] as? String ?? ""
        state.historyFile = data.appendingPathComponent("home/history/history.sqlite")
        let agents = (try? Data(contentsOf: data.appendingPathComponent("agents.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        state.agents = AgentsStatus(agents)
        state.agentsCommand = { _, done in done(agents) }
        return state
    }

    // MARK: Window

    var json: [String: Any] {
        (try? Data(contentsOf: data.appendingPathComponent("config.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    func window(section: WindowSection? = nil, onboarding: OnboardingStep? = nil, file: String) {
        let state = state()
        state.section = section ?? .general
        state.dictionary = PersonalDictionary(file: data.appendingPathComponent("home/dictionary.txt"), writer: "mac",
                                              recordsChanges: false)
        state.inputDevice = "MacBook Pro Microphone"
        state.microphones = MicrophoneChoice(devices: [
            InputDeviceInfo(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isDefault: true),
            InputDeviceInfo(uid: "USB-1", name: "Desk Mic", isDefault: false),
        ], saved: CommandLine.arguments.contains("--microphone") ? "USB-1" : "")
        if CommandLine.arguments.contains("--microphone-missing") {  // chosen, then unplugged
            state.microphones.saved = "USB-1"
            state.microphones.devices.removeLast()
        }
        state.liveWords = (json["settings"] as? [String: Any])?["transcription.live_transcript"] as? Bool ?? false
        state.dictionarySyncAvailable = true
        state.dictionarySyncOn = true
        state.dictionarySyncLine = "Synced with iCloud 2 min ago"
        if CommandLine.arguments.contains("--wake") {  // the wake phrase switched on
            state.wakeEnabled = true
        }
        state.onboarding = onboarding
        // --docs: the docs site's 780 x 540 frame (docs/public/images/mac)
        let height: CGFloat = CommandLine.arguments.contains("--docs") ? 540 : 560
        // --narrow: the window's 560 pt minimum width
        let width: CGFloat = CommandLine.arguments.contains("--narrow") ? 560 : 780
        let size = onboarding != nil ? NSSize(width: 480, height: 540) : NSSize(width: width, height: height)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let window = OffscreenWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
                              styleMask: style, backing: .buffered, defer: false)
        window.titleVisibility = onboarding == nil ? .visible : .hidden  // as AppWindow.makeWindow
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        // drawn as the key window's content would be: this process is never the active app
        window.contentView = NSHostingView(rootView: AppRoot(state: state).environment(\.controlActiveState, .key))
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        settle(window)
        saveWindow(window, file)
        window.close()
    }

    /// Lets SwiftUI lay out, load the history and draw.
    func settle(_ window: NSWindow) {
        for _ in 0..<12 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    // MARK: Pill

    func pill(name: String, phase: String, file: String) {
        let view = makePill(name: name, phase: phase)
        let size = view.bounds.size
        // the pill floats over whatever app has the focus: draw it on a plain window-like ground
        let ground = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 48, height: size.height + 40))
        ground.wantsLayer = true
        ground.appearance = appearance
        ground.layer?.backgroundColor = appearance.name == .aqua ? NSColor(white: 0.96, alpha: 1).cgColor
            : NSColor(white: 0.16, alpha: 1).cgColor
        view.frame.origin = NSPoint(x: 24, y: 20)
        ground.addSubview(view)
        save(ground, file)
    }

    func makePill(name: String, phase: String) -> PillView {
        let view = PillView()
        view.style = .cursorBubble
        view.now = { 1000 }
        view.phase = phase
        view.begin()
        if phase == "recording" {
            // a speech-like envelope, as an RMS level per frame
            for frame in 0..<80 {
                let t = Double(frame)
                view.push(0.004 + 0.06 * abs(sin(t / 3.1)) * (0.5 + 0.5 * sin(t / 11)))
                view.tick()
            }
            view.now = { 1014 }
            view.tick()
        }
        if name == "words" { view.partial = "so the plan is to ship the Mac polish first and then" }
        if phase == "transcribing" {
            var wait = SpeechWait()
            wait.update(phase: "loading-stt", since: 998, afterUpdate: true, now: 1000)
            if name == "transcribing" { wait.update(phase: phase, since: nil, afterUpdate: false) }
            view.notice = wait.label ?? ""
        }
        if phase == "cleaning" { view.now = { 1000.4 }; view.tick() }
        if phase == "status" { view.statusText = "Ready"; view.statusIcon = .check }
        view.tailX = 30
        let size = phase == "cancelled" ? NSSize(width: 214, height: 34) : view.compactSize
        view.frame = NSRect(origin: .zero, size: size)
        return view
    }

    // MARK: Output

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// The window as the window server composites it (vibrancy, grouped forms), without its shadow.
    /// CGWindowListCreateImage is looked up at run time: the macOS 15 SDK marks it unavailable.
    func saveWindow(_ window: NSWindow, _ file: String) {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        // kCGWindowListOptionIncludingWindow; kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution
        guard let image = create(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue()
        else { print("could not capture \(file)"); return }
        let url = out.appendingPathComponent(file + ".png")
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
        print(url.path)
    }

    func bitmap(_ view: NSView) -> NSBitmapImageRep {
        let scale: CGFloat = 2
        let bounds = view.bounds
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = bounds.size
        view.appearance = view.appearance ?? appearance
        appearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: bounds, to: rep) }
        return rep
    }

    func save(_ view: NSView, _ file: String) {
        let rep = bitmap(view)
        let url = out.appendingPathComponent(file + ".png")
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        print(url.path)
    }
}
