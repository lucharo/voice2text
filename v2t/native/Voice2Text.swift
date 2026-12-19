import AppKit
import ApplicationServices
import AVFoundation
import SQLite3

@main
struct Voice2TextApp {
    static func main() {
        // For the release script: whether this build's signature grants CloudKit. macOS ends a process whose
        // entitlements its embedded provisioning profile does not allow before it gets here, so an answer at all
        // proves the profile and the signature agree.
        if CommandLine.arguments.dropFirst().first == "--icloud-check" {
            let entitled = DictionarySync.cloudKitEntitled
            print(entitled ? "CloudKit: entitled" : "CloudKit: not entitled")
            exit(entitled ? 0 : 1)
        }
        // The engine's helper for the Apple Intelligence cleanup (#129, AppleCleanup.swift), and its availability.
        if CommandLine.arguments.dropFirst().first == "--apple-cleanup" { AppleCleanupServer.runMain() }
        if CommandLine.arguments.dropFirst().first == "--apple-intelligence" {
            let availability = AppleIntelligence.availability
            print("Apple Intelligence: \(availability)")
            exit(availability == "available" ? 0 : 1)
        }
        let app = NSApplication.shared
        let delegate = Voice2TextMenu()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class Voice2TextMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var engine: Process? {
        didSet { updateActivity() }
    }
    /// Activity tokens keeping macOS from App-Napping this accessory app and throttling its
    /// child engine to Utility QoS (PRI 20): engineActivity holds while the engine runs (still
    /// allowing Mac idle sleep), dictationActivity adds latencyCritical while dictating.
    private var engineActivity: NSObjectProtocol?
    private var dictationActivity: NSObjectProtocol?
    /// When this app started the engine and when it asked it to stop, for the
    /// seconds in v2t.log's "engine exited" line (#207).
    private var engineStartedAt: Date?
    private var engineStopAskedAt: Date?
    private var timer: Timer?
    private var phase = "off" {
        didSet {
            noteLifecycle(from: oldValue)
            noteDelivery(from: oldValue)
            updateActivity()
        }
    }
    /// A restart in progress (Restart, an update, a setting applied by the engine), so the
    /// pill says "Restarting…" for the stop and keeps going through the loads.
    private var restarting = false
    /// "Ready" or "Stopped", shown on the pill for a moment after a start or a stop ends.
    private var lifecycleFlash: (text: String, icon: PillView.StatusIcon, until: Date)?
    private var status: [String: Any] = [:]
    private var externalEngine: ExternalEngineKind = .none
    private var externalEngineProbe = ExternalEngineProbe.live
    private var takeover: ExternalEngineTakeover?
    private var lockFD: Int32 = -1
    private var logHandle: FileHandle?
    private var rendered = ""
    private var terminationPending = false
    private var lastTranscription: String?
    /// Current microphone (live CoreAudio default input, else newest history row), shown
    /// in the menu so a dead Bluetooth HFP link is visible before dictating (#26).
    private var currentInputDevice: String?
    private let pill = Pill()
    private lazy var recentDictations = RecentDictationsController(
        historyURL: { [weak self] in
            (self?.home ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".v2t"))
                .appendingPathComponent("history/history.sqlite")
        },
        paster: RecentDictationsPaster(
            clipboardLockURL: { [weak self] in
                (self?.home ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".v2t"))
                    .appendingPathComponent("run/clipboard.lock")
            }
        )
    )
    /// What the Voice2Text window (AppWindow.swift) shows, kept current by `syncAppState`.
    private let appState = AppState()
    private lazy var appWindow = AppWindow(state: appState)
    /// dictionary.txt kept in step with the iPhone and iPad through iCloud (DictionarySync.swift, #190).
    @MainActor private lazy var dictionarySync = DictionarySync.forThisApp(file: home.appendingPathComponent("dictionary.txt"))
    private var settingsReadForWindowAt: Date?
    private var inputDeviceReadAt: Date?
    private var liveSource: DispatchSourceRead?
    private var liveSocketID: (device: dev_t, inode: ino_t)?
    private var menuIsOpen = false
    /// config.toml as `v2t config --json` reports it, keyed `section.key`; empty
    /// when no engine is installed to ask. Re-read when the file's date changes.
    private var settings: [String: Any] = [:]
    /// The model pickers from the same call: `transcription` and `cleanup`, each a
    /// list of rows (label, note, current, available, and the `set` pairs that pick
    /// it). Empty for an engine older than the pickers, which then shows none.
    private var models: [String: Any] = [:]
    private var modelsReadAt: Date?
    /// The two pickers, refilled as each opens: a model pulled or downloaded since
    /// (by Ollama, or by the engine while it loaded) changes no config.toml date.
    /// New ones with each render: a menu can be the submenu of only one item.
    private var transcriptionPicker = NSMenu()
    private var cleanupPicker = NSMenu()
    /// Per-app processing mode metadata from `v2t config --json` (`modes`, default raw apps/bundles).
    private var processingConfig: [String: Any] = [:]
    /// Frontmost non-v2t app captured when the menu opens, for the per-app mode control (#233).
    private var frontmostApp: (name: String, bundleID: String?, icon: NSImage?)?
    private var configFile: URL?
    private var configDate: Date?
    /// The engine that was running, too old to reload itself, when a setting changed.
    private var staleEnginePID: Int?
    private var needsRestart: Bool {
        staleEnginePID != nil && status["pid"] as? Int == staleEnginePID && !engineCanReload
    }
    /// A setting changed while our engine was between processes (a reload in
    /// progress holds no lock yet): signal the replacement once it holds one.
    private var reloadWhenReady = false
    /// Restart v2t on an engine too old to restart itself: Start once it has stopped.
    private var restartWhenStopped = false
    /// `v2t update --json`, asked in the background at most hourly (the engine asks
    /// PyPI at most daily); nil until then, or when the engine predates it.
    private var updateInfo: [String: Any]?
    private var updateCheckedAt: Date?
    private var checkingForUpdate = false
    private var updating = false
    private var updateFailed = false
    private var installingEngine = false
    private var engineInstallStatus = ""
    private var engineInstallError: String?
    /// The app's version on disk when brew replaced the bundle under the running app, read as the menu opens.
    private var appliedUpdate: String?
    private var appliedCheckedAt: Date?

    /// The running engine reloads on SIGHUP and reads the config.toml these switches write
    /// (not one from --config, and no flags overriding it).
    private var engineCanReload: Bool {
        guard status["reload"] as? Bool == true, let running = status["config"] as? String, let configFile else { return false }
        return URL(fileURLWithPath: running).resolvingSymlinksInPath().path == configFile.resolvingSymlinksInPath().path
    }

    // Info.plist bakes the installing user's paths. A bundle built and signed on
    // another Mac (the only way to get a non-ad-hoc signature onto a managed
    // machine with no signing identity) carries that other user's paths, so
    // each one falls back to this user's standard locations when it is absent.
    private var home: URL {
        if let value = ProcessInfo.processInfo.environment["V2T_HOME"], !value.isEmpty {
            return URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        }
        if let value = Bundle.main.object(forInfoDictionaryKey: "V2THome") as? String,
           FileManager.default.fileExists(atPath: (value as NSString).deletingLastPathComponent) {
            return URL(fileURLWithPath: value)
        }
        return URL(fileURLWithPath: NSHomeDirectory() + "/.v2t")
    }

    /// The Python that runs the engine: the baked interpreter, else this user's
    /// `uv tool` install of voice2text, else nil (rendered as "not installed").
    private var pythonExecutable: String? {
        let environment = ProcessInfo.processInfo.environment
        let candidates = [
            Bundle.main.object(forInfoDictionaryKey: "V2TPythonExecutable") as? String,
            environment["UV_TOOL_DIR"].map { $0 + "/voice2text/bin/python" },
            environment["XDG_DATA_HOME"].map { $0 + "/uv/tools/voice2text/bin/python" },
            NSHomeDirectory() + "/.local/share/uv/tools/voice2text/bin/python",
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard acquireAppLock() else {
            NSApp.terminate(nil)
            return
        }
        item.menu = menu
        pill.configure(home: home)
        pill.onUndo = { [weak self] in self?.undoDictation() }
        pill.onLog = { [weak self] in self?.appendLog($0) }
        pill.anchor = { [weak self] in self?.item.button?.window?.frame }
        recentDictations.startHotKey()
        menu.delegate = self
        listenForLiveEvents()
        dictionarySync.onChange = { [weak self] in
            self?.rendered = ""  // the Dictionary submenu shows the sync's state
            self?.render()
        }
        dictionarySync.start()
        render()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refresh()
            self?.checkForUpdate()
            self?.refreshAppliedUpdate()
        }
        // Opening the app starts dictation once both grants exist, so nobody
        // has to press Start after a login, an upgrade or a relaunch. Without
        // them, Start stays a deliberate click that leads to the prompts.
        refresh()
        checkForUpdate()
        connectAppState()
        beginOnboardingIfNew()
        if let index = CommandLine.arguments.firstIndex(of: "--window") {
            let name = CommandLine.arguments.dropFirst(index + 1).first
            showWindow(name.flatMap(WindowSection.init(rawValue:)), activate: false)
        }
        let granted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && AXIsProcessTrusted()
        if (CommandLine.arguments.contains("--start") || granted) && externalEngine == .none {
            start()
        }
    }

    /// Opening the app again (Finder, Spotlight, `open -a Voice2Text`) while it runs opens its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(nil, activate: true)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        recentDictations.teardown()
        takeover?.cancel()
        takeover = nil
        pill.teardown()
        if let liveSource {  // a second launch that lost the lock never bound it
            liveSource.cancel()
            // A copy that handed over to /Applications quits after the new copy
            // has bound its own socket here: unlink only the one this copy made.
            let path = home.appendingPathComponent("run/live.sock").path
            var info = stat()
            if let id = liveSocketID, stat(path, &info) == 0, info.st_dev == id.device, info.st_ino == id.inode {
                unlink(path)
            }
        }
        if let engine, engine.isRunning {  // normally gone already: see applicationShouldTerminate
            engine.terminate()
            let deadline = Date().addingTimeInterval(Self.teardownGrace)
            while engine.isRunning && Date() < deadline { usleep(50_000) }
            if engine.isRunning { kill(engine.processIdentifier, SIGKILL) }
        }
        endActivities()
        logHandle?.closeFile()
        logHandle = nil
        if lockFD >= 0 { close(lockFD) }
    }

    private static let activeDictationPhases: Set<String> = [
        "recording", "transcribing", "cleaning", "delivering",
    ]

    /// Holds `.userInitiatedAllowingIdleSystemSleep` while our engine runs so macOS never
    /// App-Naps this accessory app or cascades Utility QoS throttling to its Python child,
    /// and adds `.latencyCritical` during active dictation for zero timer coalescing.
    private func updateActivity() {
        let shouldHoldEngine = engine != nil
        if shouldHoldEngine && engineActivity == nil {
            engineActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Keep Voice2Text push-to-talk engine responsive"
            )
        } else if !shouldHoldEngine, let token = engineActivity {
            ProcessInfo.processInfo.endActivity(token)
            engineActivity = nil
        }

        let shouldHoldDictation = Self.activeDictationPhases.contains(phase)
        if shouldHoldDictation && dictationActivity == nil {
            dictationActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Voice2Text active dictation"
            )
        } else if !shouldHoldDictation, let token = dictationActivity {
            ProcessInfo.processInfo.endActivity(token)
            dictationActivity = nil
        }
    }

    private func endActivities() {
        if let token = dictationActivity {
            ProcessInfo.processInfo.endActivity(token)
            dictationActivity = nil
        }
        if let token = engineActivity {
            ProcessInfo.processInfo.endActivity(token)
            engineActivity = nil
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine else {
            takeover?.cancel()
            takeover = nil
            return .terminateNow
        }
        terminationPending = true
        phase = "stopping"
        render()
        terminateEngine(engine)
        return .terminateLater
    }

    /// How long the engine may still run after it has cleared its status file, the
    /// last step of its shutdown, before SIGKILL. Exiting from there takes
    /// milliseconds; only a hung teardown (a CoreAudio deadlock, PortAudio#1174,
    /// holding the microphone) is still running after this.
    static let teardownGrace: TimeInterval = 5

    /// SIGTERM, then SIGKILL only if the engine finished its work and cleared its
    /// status but is still running `teardownGrace` later. Work in hand, however long
    /// (an Ollama cleanup may take a minute), is never cut short.
    private func terminateEngine(_ process: Process) {
        let pid = process.processIdentifier
        if engineStopAskedAt == nil {
            engineStopAskedAt = Date()
            appendLog("stopping the engine (pid \(pid))")
        }
        process.terminate()
        let status = home.appendingPathComponent("run/status.json").path
        var clearedAt: Date?
        // In the common modes: while quitting, AppKit waits for the engine in its modal
        // panel mode, where a default-mode timer never fires and a hung teardown would hold
        // the quit forever.
        let timer = Timer(timeInterval: 1, repeats: true) { timer in
            guard process.isRunning else { timer.invalidate(); return }
            guard !FileManager.default.fileExists(atPath: status) else { clearedAt = nil; return }
            let since = clearedAt ?? Date()
            clearedAt = since
            if Date().timeIntervalSince(since) >= Self.teardownGrace {
                kill(pid, SIGKILL)
                timer.invalidate()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Quits from the run loop rather than from inside a main-queue block. Quitting
    /// waits for the engine to exit, and the engine's exit is reported on the main
    /// queue, which cannot run another block while one is still running: called from
    /// a `DispatchQueue.main.async` block, `NSApp.terminate` waited on itself and the
    /// menu said "Stopping…" until a force quit (after an in-app update, 20 Nov 2026).
    private func quitSoon() {
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }

    private func acquireAppLock() -> Bool {
        let run = home.appendingPathComponent("run")
        try? FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        chmod(home.path, 0o700)
        chmod(run.path, 0o700)
        lockFD = open(run.appendingPathComponent("menubar.lock").path, O_CREAT | O_RDWR, 0o600)
        if lockFD >= 0 { fchmod(lockFD, 0o600) }
        return lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) == 0
    }

    @objc private func start() {
        guard engine == nil && externalEngine == .none && takeover == nil && phase != "permissions" && phase != "starting" else { return }
        try? FileManager.default.removeItem(at: home.appendingPathComponent("run/last-error"))
        phase = "permissions"
        render()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            requestSystemPermissions()
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)  // only a prompt needs the focus
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.requestSystemPermissions() }
                    else { self?.phase = "permission-error"; self?.render() }
                }
            }
        default:
            phase = "permission-error"
            render()
        }
    }

    // An ungranted Accessibility prompt sends the user to System Settings; the
    // one-second refresh starts the engine as soon as the switch is on, so
    // nobody has to come back and press Start a second time.
    private func requestSystemPermissions() {
        if !AXIsProcessTrusted() { NSApp.activate(ignoringOtherApps: true) }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(prompt) else {
            phase = "awaiting-accessibility"
            render()
            return
        }
        launchEngine()
    }

    @objc private func cancelStart() {
        phase = "off"
        render()
    }

    /// Forgets this app's Microphone and Accessibility decisions and asks again.
    /// A grant made for a differently signed build with the same bundle ID (an
    /// older local build, a copy elsewhere) still shows as on in System Settings
    /// but no longer matches this signature, and flipping the switch does not
    /// always rewrite it; a reset is the one reliable way out.
    @objc private func resetPermissions() {
        for service in ["Microphone", "Accessibility"] {
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", service, Bundle.main.bundleIdentifier ?? "com.lucharo.voice2text"]
            do {
                try reset.run()
                reset.waitUntilExit()
            } catch {}
        }
        phase = "off"
        start()
    }

    // Voice2Text bundles in the two install locations other than this one. They
    // share one bundle ID, and macOS keeps a single Microphone and Accessibility
    // grant per ID pinned to one signature, so whichever copy asked last revokes
    // the other's. /Applications (the Homebrew cask) is the copy to keep.
    private static let systemCopy = URL(fileURLWithPath: "/Applications/Voice2Text.app")
    private static let userCopy = URL(fileURLWithPath: NSHomeDirectory() + "/Applications/Voice2Text.app")

    private var otherCopy: URL? {
        let own = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        return [Self.systemCopy, Self.userCopy].first {
            $0.resolvingSymlinksInPath().standardizedFileURL != own
                && FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path)
        }
    }

    private var runningFromSystemCopy: Bool {
        Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
            == Self.systemCopy.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Whether the menu can settle the clash: from /Applications by binning the
    /// other copy, or from elsewhere by handing over to /Applications. A build
    /// folder facing only a ~/Applications copy just shows the warning.
    private var canResolveOtherCopy: Bool {
        runningFromSystemCopy || otherCopy == Self.systemCopy
    }

    /// From /Applications: bin the stray copy. From anywhere else: open the
    /// /Applications copy and, once it has launched, bin this one if it is the
    /// old ~/Applications install (a build folder is left alone) and quit.
    @objc private func resolveOtherCopy() {
        guard let other = otherCopy, engine == nil, canResolveOtherCopy else { return }
        if runningFromSystemCopy {
            NSWorkspace.shared.recycle([other]) { [weak self] _, error in
                DispatchQueue.main.async {
                    if error == nil { self?.repointLoginAgent(from: other, to: Self.systemCopy) }
                    self?.rendered = ""
                    self?.render()
                }
            }
            return
        }
        let own = Bundle.main.bundleURL
        let ownIsUserCopy = own.resolvingSymlinksInPath().standardizedFileURL
            == Self.userCopy.resolvingSymlinksInPath().standardizedFileURL
        // Release the single-instance lock so the /Applications copy can take it;
        // take it back if that copy does not launch.
        if lockFD >= 0 { close(lockFD); lockFD = -1 }
        NSWorkspace.shared.openApplication(at: Self.systemCopy, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard error == nil else {
                    _ = self.acquireAppLock()
                    self.rendered = ""
                    self.render()
                    return
                }
                guard ownIsUserCopy else { self.quitSoon(); return }
                self.repointLoginAgent(from: own, to: Self.systemCopy)
                // Quit only once the move is done; quitting first abandons it.
                NSWorkspace.shared.recycle([own]) { _, _ in
                    DispatchQueue.main.async { self.quitSoon() }
                }
            }
        }
    }

    /// `v2t service install` bakes the bundle path into the login agent; when that
    /// bundle has just gone to the Bin, point the agent at the copy that stays.
    private func repointLoginAgent(from binned: URL, to kept: URL) {
        let agent = URL(fileURLWithPath: NSHomeDirectory() + "/Library/LaunchAgents/"
            + (Bundle.main.bundleIdentifier ?? "com.lucharo.voice2text") + ".plist")
        guard let data = try? Data(contentsOf: agent),
              var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var arguments = plist["ProgramArguments"] as? [String],
              let program = arguments.first, program.hasPrefix(binned.path + "/")
        else { return }
        arguments[0] = kept.appendingPathComponent("Contents/MacOS/Voice2Text").path
        plist["ProgramArguments"] = arguments
        if let updated = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? updated.write(to: agent, options: .atomic)
        }
    }

    /// The engine's environment, shared by `v2t config` calls so both see one config.
    private func engineEnvironment(python: String) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["V2T_HOME"] = home.path
        environment["V2T_LAUNCH_CONTEXT"] = "menubar"
        // the Apple Intelligence cleanup runs this executable as its helper (#129)
        if let executable = Bundle.main.executablePath { environment["V2T_APP_EXECUTABLE"] = executable }
        let toolBin = URL(fileURLWithPath: python).deletingLastPathComponent().path
        let inheritedPath = environment["PATH"] ?? "/usr/bin:/bin"
        environment["PATH"] = "\(toolBin):/opt/homebrew/bin:/usr/local/bin:\(inheritedPath)"
        if let path = Bundle.main.object(forInfoDictionaryKey: "V2TConfig") as? String,
           FileManager.default.fileExists(atPath: path) {
            environment["V2T_CONFIG"] = path
        }
        return environment
    }

    /// Runs `v2t config <arguments> --json` (about 60 ms) and takes the settings it
    /// prints; when a `set` is refused (a bad value) the engine's message goes to the log.
    @discardableResult
    private func runConfig(_ arguments: [String]) -> Bool {
        guard let python = pythonExecutable else { settings = [:]; return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-m", "v2t", "config"] + arguments + ["--json"]
        process.environment = engineEnvironment(python: python)
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() } catch { return false }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let read = value["settings"] as? [String: Any], let path = value["config"] as? String
        else {
            // An engine older than the menu has no --json: no Settings row, no log line.
            if !arguments.isEmpty {
                appendLog("config \(arguments.joined(separator: " ")) refused: \(message.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            return false
        }
        settings = read
        models = CleanupRows.filtered(value["models"] as? [String: Any] ?? [:]) { AppleIntelligence.availability }
        processingConfig = value["processing"] as? [String: Any] ?? [:]
        modelsReadAt = Date()
        configFile = URL(fileURLWithPath: path)
        configDate = modified(configFile)
        return true
    }

    /// Read fresh each time: a URL caches its resource values, so a hand edit would go unseen.
    private func modified(_ url: URL?) -> Date? {
        url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
    }

    /// Re-read the settings when config.toml was edited by hand since the last read.
    private func loadSettings() {
        if settings.isEmpty || modified(configFile) != configDate { runConfig([]) }
    }

    /// `representedObject` is [key, value, key, value, …]: a model picker row sets
    /// a backend and its model in one write.
    @objc private func chooseSetting(_ sender: NSMenuItem) {
        guard let pairs = sender.representedObject as? [String], pairs.count >= 2, pairs.count % 2 == 0 else { return }
        guard runConfig(["set"] + pairs) else { NSSound.beep(); return }
        // SIGHUP asks the engine to apply config.toml once nothing is in hand, so a
        // dictation is never cut off: it swaps only what changed (one model, the
        // hotkey) in place; an engine older than `restart_signal` restarts itself.
        if let pid = status["pid"] as? Int, engineOwnsLock(pid) {
            if engineCanReload { kill(pid_t(pid), SIGHUP) } else { staleEnginePID = pid }
        } else if engine != nil {
            reloadWhenReady = true
        }
        rendered = ""
        render()
    }

    /// The change saved while the engine restarted reaches the replacement, which
    /// may already have read the old config.toml.
    private func sendPendingReload() {
        guard reloadWhenReady, engine != nil, let pid = status["pid"] as? Int, engineOwnsLock(pid) else { return }
        reloadWhenReady = false
        if engineCanReload { kill(pid_t(pid), SIGHUP) } else { staleEnginePID = pid }
    }

    private func launchEngine() {
        guard engine == nil else { return }
        guard let python = pythonExecutable else {
            phase = "no-engine"
            render()
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-m", "v2t"]
        process.environment = engineEnvironment(python: python)
        let log = home.appendingPathComponent("run/v2t.log")
        if let size = try? log.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1_048_576 {
            let previous = log.deletingPathExtension().appendingPathExtension("log.1")
            try? FileManager.default.removeItem(at: previous)
            try? FileManager.default.moveItem(at: log, to: previous)
        }
        let logFD = open(log.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if logFD >= 0 {
            fchmod(logFD, 0o600)
            let handle = FileHandle(fileDescriptor: logFD, closeOnDealloc: true)
            logHandle = handle
            process.standardOutput = handle
            process.standardError = handle
        }
        process.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self else { return }
                self.logEngineExit(ended)
                let shouldQuit = self.terminationPending
                let restart = self.restartWhenStopped
                self.restartWhenStopped = false
                self.reloadWhenReady = false  // the next engine reads the latest config.toml itself
                self.engine = nil
                self.logHandle?.closeFile()
                self.logHandle = nil
                self.phase = "off"
                if shouldQuit {
                    NSApp.reply(toApplicationShouldTerminate: true)
                } else if restart {
                    self.refresh()
                    self.start()
                } else {
                    self.refresh()
                }
            }
        }
        do {
            phase = "starting"
            render()
            engine = process
            engineStopAskedAt = nil
            try process.run()
            engineStartedAt = Date()
            appendLog("started the engine (pid \(process.processIdentifier), \(python))")
        } catch {
            engine = nil
            reloadWhenReady = false
            phase = "error"
            render()
        }
    }

    @objc private func stop() {
        restartWhenStopped = false
        restarting = false  // a Stop cancels a restart in progress: it ends on Stopped
        takeover?.cancel()
        takeover = nil
        if let engine { terminateEngine(engine) }
        phase = engine == nil ? "off" : "stopping"
        render()
    }

    /// Stops an external engine (orphaned/ended-session or running in a Terminal window)
    /// that holds `run/v2t.lock`, waits for the lock to free, and starts this app's own engine.
    @objc private func takeOverExternalEngine() {
        guard engine == nil, takeover == nil, let pid = externalEngine.pid else { return }
        let wasStale = externalEngine.isStale
        try? FileManager.default.removeItem(at: home.appendingPathComponent("run/last-error"))
        restarting = true
        phase = "stopping"
        rendered = ""
        render()
        let lockURL = home.appendingPathComponent("run/v2t.lock")
        let statusURL = home.appendingPathComponent("run/status.json")
        let controller = ExternalEngineTakeover(
            pid: pid,
            wasStale: wasStale,
            lockURL: lockURL,
            statusURL: statusURL,
            grace: Self.teardownGrace,
            probe: externalEngineProbe,
            onLog: { [weak self] in self?.appendLog($0) },
            onDone: { [weak self] outcome in
                guard let self else { return }
                self.takeover = nil
                switch outcome {
                case .readyToStart:
                    self.externalEngine = .none
                    self.status = [:]
                    self.restarting = false
                    self.phase = "off"
                    self.rendered = ""
                    self.start()
                case .failed(let reason):
                    self.restarting = false
                    self.appendLog("takeover failed: \(reason)")
                    self.phase = "error"
                    self.rendered = ""
                    self.refresh()
                }
            }
        )
        takeover = controller
        controller.begin()
    }

    /// Whether the running engine restarts itself on SIGHUP: every engine that
    /// reports `reload` (true or false) installs the handler; an older one dies of it.
    private var engineRestartsOnSignal: Bool {
        status["reload"] is Bool
    }

    /// Restarts only the engine, never this app: a signal, so it restarts itself once
    /// nothing is in hand (same PID, fresh code and config), else Stop then Start.
    /// SIGUSR2 where the engine names it (SIGHUP there only applies settings in place).
    @objc private func restartEngine() {
        if let pid = status["pid"] as? Int, engineOwnsLock(pid), engineRestartsOnSignal {
            appendLog("restart requested")
            restarting = true
            kill(pid_t(pid), status["restart_signal"] as? String == "USR2" ? SIGUSR2 : SIGHUP)
        } else if let engine {
            appendLog("restart requested: stopping, then starting")
            restarting = true
            terminateEngine(engine)
            phase = "stopping"
            restartWhenStopped = true  // after the reset in a Stop, which this is not
            render()
        }
    }

    /// Runs `python -m v2t <arguments>` off the main thread and parses the JSON it prints.
    private static func engineJSON(_ python: String, _ arguments: [String], _ environment: [String: String]) -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-m", "v2t"] + arguments
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }  // an engine with no `update` verb
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Asks the engine, in the background and at most hourly, whether a newer v2t is
    /// out and how this install upgrades; the engine itself asks PyPI at most daily.
    private func checkForUpdate() {
        guard !checkingForUpdate, !updating, let python = pythonExecutable else { return }
        if let last = updateCheckedAt, Date().timeIntervalSince(last) < 3600 { return }
        updateCheckedAt = Date()
        checkingForUpdate = true
        var arguments = ["update", "--json", "--app", Bundle.main.bundlePath]
        if let version = Self.runningVersion {
            arguments += ["--app-version", version]
        }
        let environment = engineEnvironment(python: python)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.engineJSON(python, arguments, environment)
            DispatchQueue.main.async {
                guard let self else { return }
                self.checkingForUpdate = false
                self.updateInfo = result
                self.rendered = ""
                self.render()
            }
        }
    }

    private static let runningVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    /// The version in the bundle's Info.plist on disk, which brew rewrites when it upgrades the app in place.
    private static var versionOnDisk: String? {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
        return NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String
    }

    /// Notices, at most once a minute or as the menu opens, that brew put a newer app on disk
    /// under the running one, for the badge and the "update applied" row.
    private func refreshAppliedUpdate(force: Bool = false) {
        if !force, let last = appliedCheckedAt, Date().timeIntervalSince(last) < 60 { return }
        appliedCheckedAt = Date()
        let onDisk = Self.versionOnDisk.flatMap { $0 == Self.runningVersion ? nil : $0 }
        guard onDisk != appliedUpdate else { return }
        appliedUpdate = onDisk
        render()
    }

    private var availableUpdate: String? {
        guard let info = updateInfo, info["update"] as? Bool == true else { return nil }
        return info["latest"] as? String
    }

    /// Runs the upgrade commands the engine named (uv, brew), their output going to
    /// the log, then restarts the engine, or quits and reopens the app when the app
    /// itself was replaced.
    @objc private func runUpdate() {
        guard !updating, let info = updateInfo, info["update"] as? Bool == true,
              let commands = info["commands"] as? [[String]], !commands.isEmpty,
              let python = pythonExecutable else { return }
        updating = true
        updateFailed = false
        rendered = ""
        render()
        appendLog("updating to \(info["latest"] as? String ?? "?"): "
            + commands.map { $0.joined(separator: " ") }.joined(separator: "; "))
        let environment = engineEnvironment(python: python)
        let log = home.appendingPathComponent("run/v2t.log").path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var failed: String?
            for command in commands where failed == nil {
                guard let executable = command.first else { continue }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = Array(command.dropFirst())
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                let fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0o600)
                if fd >= 0 {
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    process.standardOutput = handle
                    process.standardError = handle
                }
                do {
                    try process.run()
                    process.waitUntilExit()
                    if process.terminationStatus != 0 { failed = "\(executable) exited \(process.terminationStatus)" }
                } catch {
                    failed = "\(executable): \(error.localizedDescription)"
                }
            }
            DispatchQueue.main.async { self?.finishUpdate(failed: failed, info: info, python: python) }
        }
    }

    private func finishUpdate(failed: String?, info: [String: Any], python: String) {
        updating = false
        if let failed {
            updateFailed = true
            appendLog("update failed: \(failed)")
            rendered = ""
            render()
            return
        }
        appendLog("update done")
        updateInfo = nil
        updateCheckedAt = nil  // the next check reads the new versions
        if info["restart"] as? String == "app", let relaunch = info["relaunch"] as? [String], !relaunch.isEmpty {
            relaunchApp(relaunch, python: python)
        } else {
            restartEngine()
            rendered = ""
            render()
        }
    }

    /// Quits, and runs `command` (reopen, or rebuild and reopen) once this process
    /// has gone. The waiter is a shell in a session of its own, so a login agent's
    /// teardown of this app's process group does not take it along, and it needs no
    /// engine: a relaunch into an app brew replaced works before v2t is installed.
    private func relaunchApp(_ command: [String], python: String?) {
        let script = "while kill -0 \"$1\" 2>/dev/null; do sleep 0.5; done; shift; exec \"$@\""
        let arguments = ["/bin/sh", "-c", script, "sh", String(getpid())] + command
        let environment = (python.map(engineEnvironment) ?? ProcessInfo.processInfo.environment).map { "\($0)=\($1)" }
        let log = home.appendingPathComponent("run/v2t.log").path
        guard Self.spawnInOwnSession(arguments, environment: environment, log: log) else {
            appendLog("could not relaunch; quit and reopen Voice2Text")
            return
        }
        appendLog("quitting to relaunch: \(command.joined(separator: " "))")
        restarting = true  // the pill says "Restarting…", not "Stopping…", while the update relaunches
        quitSoon()
    }

    /// Starts `arguments` as the leader of a new session, with stdin from /dev/null and its
    /// output appended to `log`. It inherits no other descriptor: holding menubar.lock would
    /// make the reopened app quit as a second copy.
    private static func spawnInOwnSession(_ arguments: [String], environment: [String], log: String) -> Bool {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, arguments[0], &actions, &attributes, argv, envp) == 0
    }

    private func refresh() {
        if takeover != nil {
            render()
            return
        }
        let url = home.appendingPathComponent("run/status.json")
        let lockURL = home.appendingPathComponent("run/v2t.lock")
        let previousExternal = externalEngine
        let lockPID = ExternalEngineProbe.lockHolderPID(lockURL: lockURL)
        let classifiedExternal: ExternalEngineKind
        if engine == nil, let lockPID {
            classifiedExternal = externalEngineProbe.classify(pid: lockPID)
        } else if engine == nil, case .terminal(let pid) = previousExternal, restarting, kill(pid, 0) == 0 {
            classifiedExternal = previousExternal
        } else {
            classifiedExternal = .none
        }
        externalEngine = classifiedExternal
        var live = false
        if !classifiedExternal.isStale,
           let data = try? Data(contentsOf: url),
           let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pid = value["pid"] as? Int,
           let lockPID, pid_t(pid) == lockPID {
            live = true
            status = value
            if phase != "stopping" {
                let before = phase
                phase = value["state"] as? String ?? phase
                // a model just loaded may have just downloaded: re-read the pickers
                if phase == "idle" && before != "idle" { configDate = nil }
            }
        }
        if phase == "awaiting-accessibility" && AXIsProcessTrusted() {
            launchEngine()
            return
        }
        if classifiedExternal.isStale {
            status = [:]
            if !["permissions", "permission-error", "awaiting-accessibility", "stopping"].contains(phase) {
                phase = "stale-engine"
            }
            render()
            return
        }
        // Our engine is still running but has cleared its status: it is replacing itself to
        // apply a setting or a Restart (`os.execv`, same PID). Say so until it reports a load.
        if !live, engine != nil, ["idle", "cancelled", "delivering"].contains(phase) {
            restarting = true
            phase = "starting"
        }
        // A terminal engine starting up or asked to Restart holds no status yet while execing
        // under the same PID: keep saying Starting/Restarting while that PID lives.
        if !live, engine == nil, case .terminal(let pid) = externalEngine, kill(pid, 0) == 0 {
            phase = "starting"
            sendPendingReload()
            render()
            return
        }
        if !live && engine == nil && externalEngine == .none && !["permissions", "permission-error", "awaiting-accessibility", "error", "no-engine"].contains(phase) {
            phase = "off"
            status = [:]
            try? FileManager.default.removeItem(at: url)
        }
        if engine == nil && externalEngine == .none,
           let message = try? String(contentsOf: home.appendingPathComponent("run/last-error"), encoding: .utf8),
           !message.isEmpty {
            phase = "error"
        }
        sendPendingReload()
        render()
    }

    /// Binds run/live.sock, where the engine sends each status change as it
    /// happens and, while recording, the input level for the pill's waveform.
    /// The one-second status poll stays the fallback, and the only source for
    /// an engine that predates the socket (its pill shows no waveform).
    private func listenForLiveEvents() {
        let path = home.appendingPathComponent("run/live.sock").path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString.map { UInt8(bitPattern: $0) }  // NUL-terminated
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        unlink(path)  // left behind by a previous run
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { close(fd); return }
        chmod(path, 0o600)
        var info = stat()
        if stat(path, &info) == 0 { liveSocketID = (info.st_dev, info.st_ino) }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in self?.readLiveEvents(fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
        liveSource = source
    }

    private func readLiveEvents(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var statusChanged = false
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { break }
            guard let event = try? JSONSerialization.jsonObject(with: Data(buffer[..<count])) as? [String: Any]
            else { continue }
            if let level = event["level"] as? Double {
                pill.push(level: level)
            } else {
                statusChanged = true
            }
        }
        // The engine writes status.json just before it sends the event, so a
        // re-read goes through the same ownership checks as the poll.
        if statusChanged { refresh() }
    }

    private func engineOwnsLock(_ pid: Int) -> Bool {
        ExternalEngineProbe.lockHolderPID(lockURL: home.appendingPathComponent("run/v2t.lock")) == pid_t(pid)
    }

    /// What the pill says while the engine starts, loads, stops or restarts, so a hotkey
    /// pressed then is not met with silence; nil when nothing is starting or stopping.
    private var lifecycleStatus: (text: String, icon: PillView.StatusIcon)? {
        switch phase {
        case "permissions", "starting": return (restarting ? "Restarting…" : "Starting…", .spinner)
        // a Restart reads Restarting… through its loads; a start or an in-place model swap names the model
        case "loading-stt": return (restarting ? "Restarting…" : "Loading speech model…", .spinner)
        case "loading-cleanup": return (restarting ? "Restarting…" : "Loading cleanup model…", .spinner)
        case "stopping": return (restarting || restartWhenStopped || updating ? "Restarting…" : "Stopping…", .spinner)
        default: break
        }
        if let flash = lifecycleFlash, flash.until > Date() { return (flash.text, flash.icon) }
        return nil
    }

    private func updatePill() {
        let done = doneFlash.flatMap { $0.until > Date() ? $0.text : nil }
        pill.update(phase: phase, partial: status["partial"] as? String ?? "",
                    notice: status["notice"] as? String ?? "",
                    liveTranscript: status["live_transcript"] as? Bool ?? false, lifecycle: lifecycleStatus,
                    handsFree: status["hands_free"] as? Bool ?? false, hotkeyName: hotkeyName, done: done)
    }

    /// "Pasted · 41 words", shown where the dictation was for a moment after the paste.
    private var doneFlash: (text: String, until: Date)?
    static let doneFlashSeconds: TimeInterval = 1.2

    /// The engine's last paste, from the idle status that follows it (`delivered`, sent once).
    private func noteDelivery(from before: String) {
        guard let text = PillView.doneText(from: before, to: phase, status: status) else {
            if phase == "recording" { doneFlash = nil }
            return
        }
        let until = Date().addingTimeInterval(Self.doneFlashSeconds)
        doneFlash = (text, until)
        let timer = Timer(fire: until.addingTimeInterval(0.05), interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            if let flash = self.doneFlash, flash.until <= Date() { self.doneFlash = nil }
            self.updatePill()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The key's name as the pill shows it: "fn", "Right ⌘".
    private var hotkeyName: String {
        switch settings["hotkey.key"] as? String {
        case "cmd_r": "Right ⌘"
        case "cmd_l": "Left ⌘"
        case "alt_r": "Right ⌥"
        case "alt_l": "Left ⌥"
        case "ctrl_r": "Right ⌃"
        case "ctrl_l": "Left ⌃"
        default: "fn"
        }
    }

    /// Ends a start or a stop with a short "Ready" or "Stopped" on the pill.
    private func noteLifecycle(from before: String) {
        guard phase != before else { return }
        let loading: Set = ["starting", "loading-stt", "loading-cleanup"]
        var flash: (String, PillView.StatusIcon)?
        if phase == "idle" && loading.contains(before) {
            flash = ("Ready", .check)
            restarting = false
        } else if phase == "off" && before == "stopping" {
            // A restart's stop is followed by its start; a quit takes the pill with it.
            if !restarting && !restartWhenStopped && !terminationPending && takeover == nil { flash = ("Stopped", .stopped) }
        } else if ["error", "permission-error", "no-engine", "off", "stale-engine"].contains(phase) {
            restarting = false
        }
        guard let (text, icon) = flash else { return }
        let until = Date().addingTimeInterval(Self.lifecycleFlashSeconds)
        lifecycleFlash = (text, icon, until)
        let timer = Timer(fire: until.addingTimeInterval(0.05), interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            if let flash = self.lifecycleFlash, flash.until <= Date() { self.lifecycleFlash = nil }
            self.updatePill()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    static let lifecycleFlashSeconds: TimeInterval = 1.4

    // The menu is rebuilt on every state change and every open. Layout, top to
    // bottom: a header with the state's badge and a start/stop switch, then any
    // row that needs a click (grants, another copy); tiles for History, Dictionary,
    // Log and the window; the last transcription, a click copies it; the three
    // pickers with their current values in grey; the version or a two-line update
    // row with Release Notes; More (settings, config, restart, feedback); Quit.
    private func render() {
        updatePill()
        syncAppState()
        let microphone = microphoneGranted
        let accessibility = AXIsProcessTrusted()
        let stt = status["stt"] as? String ?? ""
        let cleanup = status["cleanup"] as? String ?? ""
        // While recording with the streaming recogniser, the engine reports how
        // much it has heard so far: a word count and the tail of the text.
        let heardWords = phase == "recording" ? status["words"] as? Int ?? 0 : 0
        let heardTail = phase == "recording" ? status["partial"] as? String ?? "" : ""
        // the hotkey already works while the cleanup model loads after a start (#212)
        let cleanupLoading = status["cleanup_loading"] as? Bool == true
        // likewise the speech model, prepared by a helper process meanwhile (#244)
        let sttLoading = status["stt_loading"] as? Bool == true
        let audioWarning = status["warning"] as? String ?? ""
        let inputDevice = currentInputDevice ?? ""
        // listening for the wake phrase (v2t/wake.py): the icon becomes an ear, as the window's foot says
        let wakePhrase = status["wake"] as? String == "listening" ? status["wake_phrase"] as? String ?? "" : ""
        let other = otherCopy
        let signature = "\(wakePhrase)|\(pill.style.rawValue)|\(other?.path ?? "")|\(phase)|\(stt)|\(cleanup)|\(engine != nil)|\(externalEngine)|\(microphone)|\(accessibility)|\(lastTranscription ?? "")|\(heardWords)|\(heardTail)|\(needsRestart)|\(availableUpdate ?? "")|\(updating)|\(updateFailed)|\(appliedUpdate ?? "")|\(engineRestartsOnSignal)|\(cleanupLoading)|\(sttLoading)|\(audioWarning)|\(inputDevice)"
        guard rendered != signature else { return }
        rendered = signature
        let presentation: (String, String, NSColor?) = switch phase {
        case "permissions": ("hourglass", "Checking permissions…", nil)
        case "starting", "loading-stt": ("hourglass", "Loading transcription model…", nil)
        case "loading-cleanup": ("hourglass", "Loading cleanup model…", nil)
        case "idle" where !wakePhrase.isEmpty && !sttLoading && !cleanupLoading:
            ("ear", "Ready · listening for \u{201C}\(wakePhrase)\u{201D}", nil)
        case "idle": ("waveform", sttLoading ? "Ready · speech model loading…" : cleanupLoading ? "Ready · cleanup model loading…" : "Ready", nil)
        case "cancelled": ("arrow.uturn.backward", "Dictation cancelled · Undo available", nil)
        case "recording": ("waveform.circle.fill", heardWords > 0 ? "Recording… \(heardWords) words" : "Recording…", .systemRed)
        case "transcribing": ("ellipsis.circle", "Transcribing…", nil)
        case "cleaning": ("ellipsis.circle", "Cleaning up…", nil)
        case "delivering": ("ellipsis.circle", "Pasting…", nil)
        case "stopping": ("hourglass", "Stopping…", nil)
        case "permission-error": ("exclamationmark.triangle", "Permissions required", .systemOrange)
        case "awaiting-accessibility": ("hand.raised", "Turn on Voice2Text under Accessibility", .systemOrange)
        case "error": ("exclamationmark.triangle", "Could not start — open Log", .systemOrange)
        case "no-engine": ("exclamationmark.triangle", installingEngine ? "Installing engine…" : "Engine not installed", .systemOrange)
        case "stale-engine": ("exclamationmark.triangle", "Stale engine holding lock", .systemOrange)
        default: ("waveform.slash", "Off", nil)
        }
        let icon = NSImage(systemSymbolName: presentation.0, accessibilityDescription: presentation.1)
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: presentation.1)
        icon?.isTemplate = true
        item.button?.image = icon.map { availableUpdate != nil || appliedUpdate != nil ? badgedForUpdate($0) : $0 }
        item.button?.imagePosition = .imageOnly
        item.button?.title = ""
        item.button?.toolTip = heardTail.isEmpty ? presentation.1 : "\(presentation.1)\n…\(heardTail)"
        item.button?.contentTintColor = presentation.2
        // Streamed partials arrive while the menu may be open; rebuilding it then
        // would close a submenu under the pointer. Opening rebuilds it fresh.
        guard !menuIsOpen else { return }
        menu.removeAllItems()
        let busy = ["permissions", "starting", "stopping", "awaiting-accessibility"].contains(phase)

        // The header: what v2t is doing, and a switch that starts and stops it, as Tailscale's does.
        let header = NSMenuItem()
        header.view = MenuHeaderView(
            title: "Voice2Text", subtitle: presentation.1,
            glyph: presentation.0, tint: presentation.2,
            on: engine != nil || externalEngine.isLiveTerminal,
            switchEnabled: !busy,
            showSwitch: !externalEngine.isLiveTerminal,
            target: self, action: #selector(toggleEngine(_:)))
        menu.addItem(header)
        addAttentionRows(other: other, microphone: microphone, accessibility: accessibility, audioWarning: audioWarning)
        menu.addItem(.separator())

        let tiles = NSMenuItem()
        tiles.view = MenuTilesView(tiles: [
            ("clock.arrow.circlepath", "History", #selector(openHistory)),
            ("character.book.closed", "Dictionary", #selector(openDictionaryPage)),
            ("doc.text", "Log", #selector(openLog)),
            ("macwindow", "Open", #selector(openWindow)),
        ], target: self)
        menu.addItem(tiles)
        menu.addItem(.separator())

        if let last = lastTranscription {
            let row = add("Copy Last Transcription", action: #selector(copyLast), key: "c")
            row.attributedTitle = twoLine(excerpt(last, limit: 44), "Click to copy the last transcription")
            row.toolTip = last
        }
        let recentRow = add("Recent Dictations…", action: #selector(openRecentDictations))
        recentRow.attributedTitle = withValue("Recent Dictations…", recentDictations.shortcutDisplay)
        menu.addItem(.separator())

        if let rows = models["transcription"] as? [[String: Any]], !rows.isEmpty {
            transcriptionPicker = NSMenu()
            fillModelMenu(transcriptionPicker, rows)
            add("Transcription").attributedTitle = withValue("Transcription", stt.isEmpty ? Self.currentLabel(rows) : stt)
            menu.items.last?.submenu = transcriptionPicker
        }
        if let rows = models["cleanup"] as? [[String: Any]], !rows.isEmpty {
            cleanupPicker = NSMenu()
            fillModelMenu(cleanupPicker, rows)
            add("Cleanup").attributedTitle = withValue("Cleanup", cleanup.isEmpty ? Self.currentLabel(rows) : cleanup == "off" ? "Off" : cleanup)
            menu.items.last?.submenu = cleanupPicker
        }
        addPerAppModeRow()
        let pillStyles = NSMenu()
        for style in PillStyle.allCases {
            let row = NSMenuItem(title: style.title, action: #selector(choosePill(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = style.rawValue
            row.state = style == pill.style ? .on : .off
            pillStyles.addItem(row)
        }
        add("Pill").attributedTitle = withValue("Pill", pill.style.title)
        menu.items.last?.submenu = pillStyles
        if !inputDevice.isEmpty {
            let inputRow = add("Input", action: #selector(openSoundInputSettings))
            inputRow.attributedTitle = withValue("Input", inputDevice)
            inputRow.toolTip = "Current input device. Click to open System Settings → Sound → Input."
        }
        menu.addItem(.separator())

        addUpdateRows()
        menu.addItem(.separator())

        if appState.onboarding != nil { add("Finish Setting Up…", action: #selector(openWindow)) }
        // The rest, opened less often, under More.
        let more = NSMenu()
        func moreRow(_ title: String, _ action: Selector?, key: String = "") -> NSMenuItem {
            let row = NSMenuItem(title: title, action: action, keyEquivalent: key)
            row.target = self
            more.addItem(row)
            return row
        }
        if !settings.isEmpty { moreRow("Settings", nil).submenu = settingsMenu() }
        // the menu is built on the main thread, where the sync lives
        let dictionary = moreRow("Dictionary", nil)
        MainActor.assumeIsolated { dictionary.submenu = dictionaryMenu() }
        moreRow("Config Folder", nil).submenu = configMenu()
        _ = moreRow("Open Voice2Text…", #selector(openWindow), key: ",")
        if !busy && (engine != nil || (externalEngine.isLiveTerminal && engineRestartsOnSignal)) {
            _ = moreRow("Restart v2t", #selector(restartEngine), key: "r")
        }
        _ = moreRow("Send Feedback…", #selector(openFeedback))
        add("More").submenu = more
        add("Quit Voice2Text", action: #selector(quit), key: "q")
    }

    /// Rows that only show when something needs a click: stale/terminal engine, near-silent warning, another copy, an undo, missing grants.
    private func addAttentionRows(other: URL?, microphone: Bool, accessibility: Bool, audioWarning: String) {
        switch externalEngine {
        case .stale(let pid, let reason):
            let row = add("Take Over", action: #selector(takeOverExternalEngine))
            row.attributedTitle = twoLine("⚠︎ Stale engine holding the lock", "Click to Take over and start Voice2Text")
            row.toolTip = reason.explanation(pid: pid)
        case .terminal(let pid):
            let row = add("Running in a Terminal window", action: #selector(takeOverExternalEngine))
            row.attributedTitle = twoLine("Running in a Terminal window", "Stop it there, or Take over")
            row.toolTip = "v2t (pid \(pid)) is running in a Terminal window. Stop it there, or click to Take over and let this app run v2t."
        case .none:
            break
        }
        if let warning = InputAudio.formatWarning(audioWarning, inputDevice: currentInputDevice) {
            let row = NSMenuItem()
            row.view = MenuWarningView(
                message: warning.message,
                detail: warning.detail,
                target: self,
                action: #selector(openSoundInputSettings)
            )
            menu.addItem(row)
        }
        if pythonExecutable == nil || phase == "no-engine" {
            if installingEngine {
                let title = engineInstallStatus.isEmpty ? "Installing voice2text engine…" : engineInstallStatus
                add(title, enabled: false).attributedTitle = twoLine(title, "One-time setup")
            } else {
                let row = add("Install Engine", action: #selector(installEngineFromMenu))
                row.attributedTitle = twoLine(
                    "Install voice2text engine",
                    engineInstallError == nil ? "One-time setup (installs uv + Python 3.13)" : "Last install failed · Click to retry"
                )
            }
        }
        if let other {
            let folder = (other.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
            let warning = add("⚠︎ Another copy in \(folder)", enabled: false)
            warning.toolTip = "Both copies share one identity, so each takes the other's Microphone and Accessibility permissions."
            if engine == nil && canResolveOtherCopy {
                add(runningFromSystemCopy ? "Move Other Copy to Bin" : "Switch to /Applications Copy", action: #selector(resolveOtherCopy))
            }
        }
        if phase == "cancelled" {
            add("Undo Cancel · Resume Dictation", action: #selector(undoDictation))
        }
        if !microphone {
            add("Microphone", action: #selector(openMicrophone)).attributedTitle = twoLine("Microphone", "Click to grant")
        }
        if !accessibility {
            add("Accessibility", action: #selector(openAccessibility)).attributedTitle = twoLine("Accessibility", "Click to grant")
        }
        if globeKeyOpensSomething {
            let row = add("Globe Key", action: #selector(openKeyboardSettings))
            row.attributedTitle = twoLine("Globe Key", "Click to set Do Nothing")
            row.toolTip = "Until \"Press 🌐 key to\" is Do Nothing, pressing Fn can also open the emoji picker or switch input source, and dictated text can land there."
        }
        if phase == "awaiting-accessibility" { add("Cancel Start", action: #selector(cancelStart)) }
        if ["permission-error", "awaiting-accessibility"].contains(phase) {
            add("Reset Permissions", action: #selector(resetPermissions))
        }
    }

    /// The version, and Tailscale's two-line update rows: one to update, or one to relaunch
    /// into a version already on disk (brew upgraded the app underneath it).
    private func addUpdateRows() {
        if updating {
            add("Updating…", enabled: false).attributedTitle = twoLine("Updating to v\(availableUpdate ?? "")…", "v2t restarts when it is done")
        } else if let applied = appliedUpdate {
            add("Relaunch", action: #selector(relaunchApplied)).attributedTitle = twoLine("Version \(applied) update applied", "Click to relaunch Voice2Text")
            add("Release Notes", action: #selector(openReleaseNotes)).representedObject = applied
        } else if let latest = availableUpdate {
            add("Update", action: #selector(runUpdate)).attributedTitle = twoLine("Version \(latest) available",
                updateFailed ? "Last update failed, see Log" : "Click to update and restart")
            add("Release Notes", action: #selector(openReleaseNotes)).representedObject = latest
        } else {
            let version = "Version \(Self.runningVersion ?? "?")"
            add(version, enabled: false).attributedTitle = secondary(version)
        }
    }

    /// The configured choice in a picker's rows, for when no engine runs to report one.
    private static func currentLabel(_ rows: [[String: Any]]) -> String {
        rows.first { $0["current"] as? Bool == true }?["label"] as? String ?? ""
    }

    /// A row's name with its current value after it in grey: "Cleanup   Off".
    private func withValue(_ title: String, _ value: String) -> NSAttributedString {
        let text = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        if !value.isEmpty { text.append(NSAttributedString(string: "   ")); text.append(secondary(value)) }
        return text
    }

    private func twoLine(_ title: String, _ detail: String, titleFont: NSFont = .menuFont(ofSize: 0)) -> NSAttributedString {
        let text = NSMutableAttributedString(string: title, attributes: [.font: titleFont])
        guard !detail.isEmpty else { return text }
        text.append(NSAttributedString(string: "\n" + detail, attributes: [
            .font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return text
    }

    /// Closes the menu first: while it is open the header is not redrawn, so a switch left
    /// in hand could show a start the engine's stopping phase had refused.
    @objc private func toggleEngine(_ sender: NSSwitch) {
        let on = sender.state == .on
        menu.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if on {
                if self.externalEngine.isStale { self.takeOverExternalEngine() }
                else { self.start() }
            } else {
                self.stop()
            }
        }
    }

    @objc private func relaunchApplied() {
        relaunchApp(["/usr/bin/open", Bundle.main.bundlePath], python: pythonExecutable)
    }

    @objc private func openReleaseNotes(_ sender: NSMenuItem) {
        guard let version = sender.representedObject as? String,
              let url = URL(string: "https://github.com/lucharo/voice2text/releases/tag/v\(version)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// A picker about to open re-reads the rows (about 90 ms), unless they were read
    /// in the last few seconds, as when the menu itself just opened.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let key = menu === transcriptionPicker ? "transcription" : menu === cleanupPicker ? "cleanup" : nil
        guard let key else { return }
        if Date().timeIntervalSince(modelsReadAt ?? .distantPast) > 3 { runConfig([]) }
        fillModelMenu(menu, models[key] as? [[String: Any]] ?? [])
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        loadLastTranscription()
        loadInputDevice()
        loadSettings()
        frontmostApp = Self.captureFrontmostApp()
        refreshAppliedUpdate(force: true)
        rendered = ""
        render()
        menuIsOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuIsOpen = false
    }

    private var microphoneGranted: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// Fn is the hotkey and macOS still gives a tap of it another job: "Press 🌐 key to"
    /// is "Do Nothing" only at AppleFnUsageType 0, and the key is unset until changed.
    /// Read each time the menu is drawn, so the row goes once the setting is changed.
    private var globeKeyOpensSomething: Bool {
        guard settings["hotkey.key"] as? String ?? "fn" == "fn" else { return false }
        let domain = "com.apple.HIToolbox" as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, domain) as? Int != 0
    }

    @discardableResult
    private func add(_ title: String, action: Selector? = nil, key: String = "", enabled: Bool = true) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: key)
        row.target = self
        row.isEnabled = enabled
        menu.addItem(row)
        return row
    }

    private func secondary(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.menuFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }

    private func excerpt(_ text: String, limit: Int = 60) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count <= limit ? flat : String(flat.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The `clean` text of the newest dictation in the SQLite history. The old
    /// transcriptions.jsonl stopped growing when history moved there (#25), so
    /// reading it showed a dictation from weeks before.
    private func loadLastTranscription() {
        lastTranscription = nil
        var db: OpaquePointer?
        let path = home.appendingPathComponent("history/history.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)  // the engine may be writing the row this moment
        var row: OpaquePointer?
        let query = "SELECT clean FROM transcriptions WHERE clean IS NOT NULL AND clean != '' ORDER BY id DESC LIMIT 1"
        guard sqlite3_prepare_v2(db, query, -1, &row, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(row) }
        if sqlite3_step(row) == SQLITE_ROW, let text = sqlite3_column_text(row, 0) {
            lastTranscription = String(cString: text)
        }
    }

    private func loadInputDevice() {
        currentInputDevice = InputAudio.currentInputDevice(
            historyURL: home.appendingPathComponent("history/history.sqlite"))
    }

    @objc private func openSoundInputSettings() {
        NSWorkspace.shared.open(InputAudio.soundInputSettingsURL)
    }

    @objc private func choosePill(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = PillStyle(rawValue: raw) else { return }
        pill.style = style
        rendered = ""
        refresh()  // a dictation in progress reappears in the new style at once
    }

    @objc private func undoDictation() {
        guard phase == "cancelled", let pid = status["pid"] as? Int, engineOwnsLock(pid) else { return }
        kill(pid_t(pid), SIGUSR1)
    }

    /// How long the engine took to exit after Stop, or that it exited on its own, and
    /// how long it ran: a slow stop or start reads from v2t.log alone (#207).
    private func logEngineExit(_ ended: Process) {
        let seconds = { (since: Date?) in since.map { String(format: "%.1fs", Date().timeIntervalSince($0)) } ?? "?" }
        let how = ended.terminationReason == .uncaughtSignal ? "signal \(ended.terminationStatus)" : "status \(ended.terminationStatus)"
        let when = engineStopAskedAt == nil ? "on its own" : "\(seconds(engineStopAskedAt)) after Stop"
        appendLog("engine exited \(when) (\(how), ran \(seconds(engineStartedAt)))")
        engineStartedAt = nil
        engineStopAskedAt = nil
    }

    /// A line in the engine's log, in its format, appended (O_APPEND) so it
    /// interleaves whole with the engine's own lines.
    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let line = "\(formatter.string(from: Date())) | INFO     | menu app - \(message)\n"
        let fd = open(home.appendingPathComponent("run/v2t.log").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = line.withCString { write(fd, $0, strlen($0)) }
    }

    @objc private func copyLast() {
        guard let last = lastTranscription else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(last, forType: .string)
    }

    @objc private func openRecentDictations() {
        DispatchQueue.main.async { [weak self] in
            self?.recentDictations.open()
        }
    }

    private func openPane(_ pane: String) {
        let base = "x-apple.systempreferences:com.apple.preference.security?"
        if let url = URL(string: base + pane) { NSWorkspace.shared.open(url) }
    }

    @objc private func openMicrophone() {
        NSApp.activate(ignoringOtherApps: true)
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async { self?.rendered = ""; self?.render() }
            }
        } else {
            openPane("Privacy_Microphone")
        }
    }

    @objc private func openAccessibility() {
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(prompt)
        rendered = ""
        render()
    }

    @objc private func openKeyboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// One picker, drawn from the rows the engine sent: the label, then in small
    /// grey type whether it is downloaded or what choosing it would download. A
    /// row is picked through `chooseSetting`, so the engine reloads as for any
    /// setting; rows that cannot be picked here (an extra not installed, an
    /// Ollama model not pulled, a model set by hand) are greyed out.
    private func fillModelMenu(_ submenu: NSMenu, _ rows: [[String: Any]]) {
        submenu.removeAllItems()
        submenu.autoenablesItems = false
        submenu.delegate = self
        for row in rows {
            submenu.addItem(ModelMenu.item(row, action: #selector(chooseSetting(_:)), target: self))
        }
    }

    // MARK: Per-app processing mode (#233)

    private static let fallbackProcessingModes = [
        ProcessingModeOption(id: "none", title: "Raw"),
        ProcessingModeOption(id: "cleanup", title: "Cleanup"),
    ]

    /// Frontmost app being dictated into (ignoring Voice2Text itself when its own window is focused).
    private static func captureFrontmostApp() -> (name: String, bundleID: String?, icon: NSImage?)? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return nil }
        if let own = Bundle.main.bundleIdentifier, app.bundleIdentifier == own { return nil }
        guard let name = app.localizedName ?? app.bundleIdentifier, !name.isEmpty else { return nil }
        return (name: name, bundleID: app.bundleIdentifier, icon: app.icon)
    }

    private var processingModes: [ProcessingModeOption] {
        guard let rows = processingConfig["modes"] as? [[String: Any]], !rows.isEmpty else {
            return Self.fallbackProcessingModes
        }
        let parsed = rows.compactMap { row -> ProcessingModeOption? in
            guard let id = row["id"] as? String, let label = row["label"] as? String else { return nil }
            return ProcessingModeOption(id: id, title: label)
        }
        return parsed.isEmpty ? Self.fallbackProcessingModes : parsed
    }

    private var perAppEnabled: Bool {
        settings["cleanup.per_app"] as? Bool ?? true
    }

    private var appModeOverrides: [String: String] {
        settings["cleanup.apps"] as? [String: String] ?? [:]
    }

    private func isDefaultRawApp(name: String, bundleID: String?) -> Bool {
        let bundles = Set((processingConfig["default_raw_bundles"] as? [String] ?? []).map { $0.lowercased() })
        if let bundleID, bundles.contains(bundleID.lowercased()) { return true }
        let names = Set((processingConfig["default_raw_apps"] as? [String] ?? []).map { $0.lowercased() })
        return names.contains(name.lowercased())
    }

    private func overrideKey(for name: String, bundleID: String?) -> (key: String, mode: String)? {
        let overrides = appModeOverrides
        let byLower = Dictionary(
            overrides.map { ($0.key.trimmingCharacters(in: .whitespaces).lowercased(), ($0.key, $0.value)) },
            uniquingKeysWith: { _, latest in latest }
        )
        if let bundleID, let hit = byLower[bundleID.trimmingCharacters(in: .whitespaces).lowercased()] { return hit }
        if let hit = byLower[name.trimmingCharacters(in: .whitespaces).lowercased()] { return hit }
        return nil
    }

    private func resolvedMode(for name: String, bundleID: String?) -> (mode: String, source: String, defaultMode: String) {
        let cleanupOn = settings["cleanup.enabled"] as? Bool ?? true
        let defaultMode = isDefaultRawApp(name: name, bundleID: bundleID) ? "none" : "cleanup"
        if !cleanupOn { return ("none", "off", defaultMode) }
        if !perAppEnabled { return ("cleanup", "global", "cleanup") }
        if let hit = overrideKey(for: name, bundleID: bundleID) {
            return (hit.mode, "override", defaultMode)
        }
        return (defaultMode, defaultMode == "none" ? "default-app" : "global", defaultMode)
    }

    private func subtitleForModeSource(_ source: String) -> String {
        switch source {
        case "off": "Cleanup off globally"
        case "override": "Custom override"
        case "default-app": "Raw by default"
        default: "Default"
        }
    }

    /// Adds the interactive per-app segmented control right below Cleanup when per-app mode is active.
    private func addPerAppModeRow() {
        guard !settings.isEmpty, perAppEnabled, let target = frontmostApp else { return }
        let resolved = resolvedMode(for: target.name, bundleID: target.bundleID)
        let cleanupOn = settings["cleanup.enabled"] as? Bool ?? true
        let row = NSMenuItem()
        row.view = MenuAppModeView(
            appName: target.name,
            subtitle: subtitleForModeSource(resolved.source),
            appIcon: target.icon,
            modes: processingModes,
            selectedModeID: resolved.mode,
            enabled: cleanupOn
        ) { [weak self] chosen in
            self?.selectAppMode(appName: target.name, bundleID: target.bundleID, mode: chosen)
        }
        menu.addItem(row)
    }

    private func selectAppMode(appName: String, bundleID: String?, mode: String) {
        let defaultMode = isDefaultRawApp(name: appName, bundleID: bundleID) ? "none" : "cleanup"
        let pairs = PerAppModeSettings.settingPairs(
            appName: appName,
            bundleID: bundleID,
            chosenMode: mode,
            defaultMode: defaultMode,
            overrides: appModeOverrides
        )
        let synthetic = NSMenuItem()
        synthetic.representedObject = pairs
        chooseSetting(synthetic)
    }

    private func perAppRulesMenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let cleanupOn = settings["cleanup.enabled"] as? Bool ?? false
        if let target = frontmostApp {
            let resolved = resolvedMode(for: target.name, bundleID: target.bundleID)
            let header = NSMenuItem(title: "For \(target.name)", action: nil, keyEquivalent: "")
            header.attributedTitle = secondary("For \(target.name) (\(subtitleForModeSource(resolved.source)))")
            header.isEnabled = false
            submenu.addItem(header)
            for option in processingModes {
                let item = NSMenuItem(title: option.title, action: #selector(chooseSetting(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = PerAppModeSettings.settingPairs(
                    appName: target.name,
                    bundleID: target.bundleID,
                    chosenMode: option.id,
                    defaultMode: resolved.defaultMode,
                    overrides: appModeOverrides
                )
                item.state = option.id == resolved.mode ? .on : .off
                item.isEnabled = cleanupOn && perAppEnabled
                submenu.addItem(item)
            }
            if resolved.source == "override" {
                let reset = NSMenuItem(title: "Reset \(target.name) to Default", action: #selector(chooseSetting(_:)), keyEquivalent: "")
                reset.target = self
                reset.representedObject = PerAppModeSettings.resetPairs(
                    appName: target.name,
                    bundleID: target.bundleID,
                    overrides: appModeOverrides
                )
                reset.isEnabled = cleanupOn && perAppEnabled
                submenu.addItem(reset)
            }
            submenu.addItem(.separator())
        }
        let overrides = appModeOverrides.sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
        if !overrides.isEmpty {
            let heading = NSMenuItem(title: "Custom Overrides (click to reset)", action: nil, keyEquivalent: "")
            heading.attributedTitle = secondary("Custom overrides (click to reset)")
            heading.isEnabled = false
            submenu.addItem(heading)
            let labels = Dictionary(uniqueKeysWithValues: processingModes.map { ($0.id, $0.title) })
            for (appKey, modeID) in overrides {
                let item = NSMenuItem(title: appKey, action: #selector(chooseSetting(_:)), keyEquivalent: "")
                item.target = self
                item.attributedTitle = withValue(appKey, labels[modeID] ?? modeID)
                item.representedObject = ["cleanup.apps.\(appKey)", "default"]
                item.isEnabled = cleanupOn && perAppEnabled
                submenu.addItem(item)
            }
            submenu.addItem(.separator())
        }
        let note = NSMenuItem(title: "Raw by default: terminals, editors, agents", action: nil, keyEquivalent: "")
        note.attributedTitle = secondary("Raw by default: Terminal, iTerm2, Ghostty, Warp, WezTerm, kitty, Alacritty, editors & agents")
        note.isEnabled = false
        submenu.addItem(note)
        return submenu
    }

    /// Each switch writes one line of config.toml through `v2t config set`, so
    /// the file stays the one place settings live.
    private func settingsMenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false  // rows that depend on another switch grey out
        func row(_ title: String, _ key: String, _ value: String, on: Bool, enabled: Bool = true, indent: Int = 0) {
            let item = NSMenuItem(title: title, action: #selector(chooseSetting(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [key, value]
            item.state = on ? .on : .off
            item.isEnabled = enabled
            item.indentationLevel = indent
            submenu.addItem(item)
        }
        func toggle(_ title: String, _ key: String, enabled: Bool = true, indent: Int = 0) {
            let on = settings[key] as? Bool ?? false
            row(title, key, on ? "false" : "true", on: on, enabled: enabled, indent: indent)
        }
        toggle("Live Words in Bubble (Experimental)", "transcription.live_transcript")
        // The words from Nemotron's stream instead of the backend's own previews; the
        // pasted text is unchanged. Display only, so it greys out with the live words off.
        let nemotron = settings["transcription.preview"] as? String == "nemotron"
        row("From Nemotron (Experimental)", "transcription.preview", nemotron ? "backend" : "nemotron",
            on: nemotron, enabled: settings["transcription.live_transcript"] as? Bool ?? false, indent: 1)
        submenu.addItem(.separator())
        let cleanup = settings["cleanup.enabled"] as? Bool ?? false
        toggle("Clean Up Text", "cleanup.enabled")
        let mode = settings["cleanup.mode"] as? String
        row("Casual", "cleanup.mode", "casual", on: mode == "casual", enabled: cleanup, indent: 1)
        row("Strict", "cleanup.mode", "strict", on: mode == "strict", enabled: cleanup, indent: 1)
        toggle("Choose Mode by App", "cleanup.per_app", enabled: cleanup, indent: 1)
        let perAppRow = NSMenuItem(title: "Per-App Rules", action: nil, keyEquivalent: "")
        perAppRow.indentationLevel = 1
        perAppRow.isEnabled = cleanup && perAppEnabled
        perAppRow.submenu = perAppRulesMenu()
        submenu.addItem(perAppRow)
        submenu.addItem(.separator())
        let keys = NSMenu()
        let hotkey = settings["hotkey.key"] as? String
        for (value, title) in Self.hotkeys {
            let item = NSMenuItem(title: title, action: #selector(chooseSetting(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ["hotkey.key", value]
            item.state = value == hotkey ? .on : .off
            keys.addItem(item)
        }
        let hotkeyRow = NSMenuItem(title: "Hotkey", action: nil, keyEquivalent: "")
        hotkeyRow.submenu = keys
        submenu.addItem(hotkeyRow)
        submenu.addItem(.separator())
        toggle("Save History", "behavior.save_history")
        toggle("Keep Recent Recordings", "behavior.keep_last_audio")
        submenu.addItem(.separator())
        let loginRow = NSMenuItem(title: "Start at Login", action: #selector(toggleStartAtLogin), keyEquivalent: "")
        loginRow.target = self
        loginRow.state = LoginItem.isEnabled() ? .on : .off
        submenu.addItem(loginRow)
        if needsRestart {
            let running = status["config"] as? String
            let note = status["reload"] as? Bool == false ? "This v2t's launch flags override these settings"
                : running.map { "This v2t reads \(($0 as NSString).abbreviatingWithTildeInPath)" }
                ?? (externalEngine.isLiveTerminal ? "Restart v2t in its terminal to apply" : "Stop and start v2t to apply")
            submenu.addItem(.separator())
            let item = NSMenuItem(title: note, action: nil, keyEquivalent: "")
            item.attributedTitle = secondary(note)
            item.isEnabled = false
            submenu.addItem(item)
        }
        return submenu
    }

    private static let hotkeys = [
        ("fn", "fn (Globe)"), ("cmd_r", "Right Command"), ("cmd_l", "Left Command"),
        ("alt_r", "Right Option"), ("alt_l", "Left Option"), ("ctrl_r", "Right Control"), ("ctrl_l", "Left Control"),
    ]

    private func configMenu() -> NSMenu {
        let submenu = NSMenu()
        let path = (home.path as NSString).abbreviatingWithTildeInPath
        let location = NSMenuItem(title: path, action: nil, keyEquivalent: "")
        location.attributedTitle = secondary(path)
        submenu.addItem(location)
        for (title, action) in [("Open in Finder", #selector(openConfig)), ("Copy Path", #selector(copyConfigPath)),
                                ("Edit config.toml", #selector(editConfig))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            submenu.addItem(item)
        }
        return submenu
    }

    @objc private func openConfig() { NSWorkspace.shared.open(home) }
    @objc private func copyConfigPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(home.path, forType: .string)
    }

    /// The file `v2t config` reported, else the engine's own rule: an inherited
    /// V2T_CONFIG, else the baked one if it exists, else home/config.toml.
    private var editableConfigFile: URL {
        if let configFile { return configFile }
        let baked = (Bundle.main.object(forInfoDictionaryKey: "V2TConfig") as? String)
            .flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        let custom = ProcessInfo.processInfo.environment["V2T_CONFIG"] ?? baked
        return custom.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? home.appendingPathComponent("config.toml")
    }

    /// Opens config.toml in the default text editor, writing the commented
    /// template first when there is no file yet.
    @objc private func editConfig() {
        let file = editableConfigFile
        if !FileManager.default.fileExists(atPath: file.path), let python = pythonExecutable {
            let initialise = Process()
            initialise.executableURL = URL(fileURLWithPath: python)
            initialise.arguments = ["-m", "v2t", "config", "--init"]
            initialise.environment = engineEnvironment(python: python)
            initialise.standardOutput = FileHandle.nullDevice
            try? initialise.run()
            initialise.waitUntilExit()
        }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-t", file.path]
        try? open.run()
    }
    @objc private func openHistory() { showWindow(.history, activate: true) }
    @objc private func openDictionaryPage() { showWindow(.dictionary, activate: true) }
    @objc private func openWindow() { showWindow(nil, activate: true) }

    // MARK: The window

    /// Wires the window's buttons to the menu's own code paths.
    private func connectAppState() {
        appState.historyFile = home.appendingPathComponent("history/history.sqlite")
        appState.choose = { [weak self] pairs in
            guard let self else { return }
            // the same path as a menu row: chooseSetting reads the pairs from the item
            let row = NSMenuItem()
            row.representedObject = pairs
            self.chooseSetting(row)
        }
        appState.start = { [weak self] in
            guard let self else { return }
            if self.externalEngine.isStale { self.takeOverExternalEngine() }
            else { self.start() }
        }
        appState.installEngine = { [weak self] in self?.runEngineInstall() }
        appState.setStartAtLogin = { [weak self] enabled in
            guard let self else { return }
            _ = LoginItem.setEnabled(enabled) { self.appendLog($0) }
            self.rendered = ""
            self.render()
        }
        appState.openLog = { [weak self] in self?.openLog() }
        appState.requestMicrophone = { [weak self] in self?.openMicrophone() }
        appState.requestAccessibility = { [weak self] in self?.openAccessibility() }
        appState.openKeyboardSettings = { [weak self] in self?.openKeyboardSettings() }
        appState.choosePill = { [weak self] raw in
            guard let self, let style = PillStyle(rawValue: raw) else { return }
            self.pill.style = style
            self.rendered = ""
            self.refresh()  // as the menu's Pill submenu: a dictation in progress reappears in the new style
        }
        appState.openSoundSettings = { [weak self] in self?.openSoundInputSettings() }
        appState.openDictionaryFile = { [weak self] in self?.openDictionary() }
        appState.setDictionarySync = { [weak self] on in
            MainActor.assumeIsolated { self?.dictionarySync.enabled = on }
        }
        // the Mac's sync dates changes from the file itself, so the window notes none of its own
        appState.dictionary = PersonalDictionary(file: home.appendingPathComponent("dictionary.txt"), writer: "mac",
                                                 recordsChanges: false,
                                                 lockFile: home.appendingPathComponent("dictionary.lock"))
        appState.finishOnboarding = { [weak self] in
            UserDefaults.standard.set(true, forKey: "onboardingDone")
            self?.appState.onboarding = nil
            self?.appState.section = .general
            self?.appWindow.resizeForMain()
            self?.rendered = ""
            self?.render()
        }
        appState.importLegacyHistory = { [weak self] done in
            // whenever the JSONL is there: the import is incremental (meta.legacy_offset), so it also
            // takes lines an older engine appended since, and retries one that was cut short
            guard let self, let python = self.pythonExecutable,
                  FileManager.default.fileExists(atPath: self.home.appendingPathComponent("history/transcriptions.jsonl").path)
            else { done(); return }
            let environment = self.engineEnvironment(python: python)
            DispatchQueue.global(qos: .userInitiated).async {
                // reading the history creates the database and imports the JSONL, which stays
                _ = Self.engineJSON(python, ["history", "--last", "1", "--json"], environment)
                DispatchQueue.main.async { done() }
            }
        }
        appState.agentsCommand = { [weak self] arguments, done in
            guard let self, let python = self.pythonExecutable else { done(nil); return }
            let environment = self.engineEnvironment(python: python)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.engineJSON(python, ["agents"] + arguments + ["--json"], environment)
                DispatchQueue.main.async { done(result) }
            }
        }
    }

    /// A first launch (no config.toml and no history yet), or one that quit mid-setup,
    /// opens the onboarding. New installs use Python's default per-app cleanup (skipping
    /// terminals, code editors and coding agents for speed); onboarding lets users switch.
    private func beginOnboardingIfNew() {
        let defaults = UserDefaults.standard
        let hasConfigOrHistory = FileManager.default.fileExists(atPath: editableConfigFile.path)
            || ["history/history.sqlite", "history/transcriptions.jsonl"].contains {
                FileManager.default.fileExists(atPath: home.appendingPathComponent($0).path)
            }
        guard OnboardingFlow.shouldBegin(
            hasConfigOrHistory: hasConfigOrHistory,
            started: defaults.bool(forKey: "onboardingStarted"),
            done: defaults.bool(forKey: "onboardingDone")
        ) else { return }
        defaults.set(true, forKey: "onboardingStarted")
        appState.onboarding = .permissions
        // After launch has finished, when an app opened from Finder is active: it comes
        // to the front then, and one started in the background opens behind.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.showWindow(nil, activate: false)
        }
    }

    private func showWindow(_ section: WindowSection?, activate: Bool) {
        runConfig([])  // a model pulled or downloaded since changes no config.toml date
        settingsReadForWindowAt = Date()
        appWindow.show(section, activate: activate)
        loadInputDevice()
        inputDeviceReadAt = Date()
        syncAppState()
    }

    /// Copies what the menu knows into the window's state, changing only what changed.
    private func syncAppState() {
        let state = appState
        func assign<T: Equatable>(_ key: ReferenceWritableKeyPath<AppState, T>, _ value: T) {
            if state[keyPath: key] != value { state[keyPath: key] = value }
        }
        let shown = appWindow.isVisible || state.onboarding != nil
        // The window shows whether each model is downloaded or pulled: re-read when config.toml
        // changed (at most every 3 s) and every 15 s anyway, since a download changes no file of ours.
        let sinceRead = Date().timeIntervalSince(settingsReadForWindowAt ?? .distantPast)
        if shown, sinceRead > 15 || (sinceRead > 3 && (settings.isEmpty || modified(configFile) != configDate)) {
            settingsReadForWindowAt = Date()
            runConfig([])
        }
        // General names the microphone: re-read it while the window shows, as the menu does when it opens, so a
        // change made in Sound Settings shows within a few seconds
        if shown, Date().timeIntervalSince(inputDeviceReadAt ?? .distantPast) > 3 {
            inputDeviceReadAt = Date()
            loadInputDevice()
        }
        // the window's model rows and download progress treat a speech model still loading
        // behind a live hotkey (#244) as loading, as before the hotkey went live first
        let windowPhase = phase == "idle" && status["stt_loading"] as? Bool == true ? "loading-stt" : phase
        assign(\.phase, windowPhase)
        assign(\.engineInstalled, pythonExecutable != nil)
        assign(\.installingEngine, installingEngine)
        assign(\.engineInstallStatus, engineInstallStatus)
        assign(\.engineInstallError, engineInstallError)
        assign(\.startAtLogin, LoginItem.isEnabled())
        assign(\.microphone, microphoneGranted)
        assign(\.accessibility, AXIsProcessTrusted())
        assign(\.cleanupEnabled, settings["cleanup.enabled"] as? Bool ?? true)
        assign(\.cleanupPerApp, settings["cleanup.per_app"] as? Bool ?? true)
        assign(\.cleanupEngine, settings["cleanup.engine"] as? String ?? "")
        assign(\.cleanupModel, settings["cleanup.model"] as? String ?? "")
        assign(\.hotkey, settings["hotkey.key"] as? String ?? "fn")
        assign(\.pillStyle, pill.style.rawValue)
        assign(\.inputDevice, currentInputDevice ?? "")
        assign(\.liveWords, settings["transcription.live_transcript"] as? Bool ?? false)
        assign(\.wakeEnabled, settings["wake.enabled"] as? Bool ?? false)
        assign(\.wakePhrase, settings["wake.phrase"] as? String ?? "start dictating")
        assign(\.wakeSilence, settings["wake.silence_s"] as? Int ?? 3)
        assign(\.wakeListening, status["wake"] as? String == "listening")
        assign(\.wakeUnavailable, status["wake"] as? String == "unavailable")
        assign(\.handsFree, phase == "recording" && status["hands_free"] as? Bool == true)
        MainActor.assumeIsolated {
            assign(\.dictionarySyncAvailable, dictionarySync.status != .unavailable)
            assign(\.dictionarySyncOn, dictionarySync.enabled)
            assign(\.dictionarySyncLine, dictionarySync.describe())
        }
        if shown { assign(\.globeKeyConflict, globeKeyOpensSomething) }
        assign(\.speech, (models["transcription"] as? [[String: Any]] ?? []).map(ModelRow.init))
        assign(\.cleanup, (models["cleanup"] as? [[String: Any]] ?? []).map(ModelRow.init))
        assign(\.cleanupCustom, models["cleanup_custom"] as? String ?? "")
        var bytes: Int64?
        if shown, ["starting", "permissions", "loading-stt"].contains(windowPhase),
           let folder = state.speech.first(where: \.current)?.downloadDir {
            bytes = Self.folderSize(URL(fileURLWithPath: folder))
        }
        assign(\.downloadedBytes, bytes)
    }

    /// The bytes under `folder`, partial downloads included: how far a first download has got.
    private static func folderSize(_ folder: URL) -> Int64? {
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey])
        else { return nil }
        var total: Int64 = 0
        for case let file as URL in files {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink != true { total += Int64(values?.fileSize ?? 0) }
        }
        return total
    }
    /// Open the file, and iCloud sync's switch and state.
    @MainActor private func dictionaryMenu() -> NSMenu {
        let submenu = NSMenu()
        let open = NSMenuItem(title: "Open dictionary.txt", action: #selector(openDictionary), keyEquivalent: "")
        open.target = self
        submenu.addItem(open)
        submenu.addItem(.separator())
        if dictionarySync.status != .unavailable {
            let toggle = NSMenuItem(title: "Sync with iCloud", action: #selector(toggleDictionarySync), keyEquivalent: "")
            toggle.target = self
            toggle.state = dictionarySync.enabled ? .on : .off
            submenu.addItem(toggle)
        }
        let line = dictionarySync.describe()
        let state = NSMenuItem(title: line, action: nil, keyEquivalent: "")
        state.isEnabled = false
        state.attributedTitle = secondary(line)
        submenu.addItem(state)
        return submenu
    }
    @MainActor @objc private func toggleDictionarySync() { dictionarySync.enabled.toggle() }
    @objc private func openDictionary() {
        let url = home.appendingPathComponent("dictionary.txt")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        NSWorkspace.shared.open(url)
    }
    @objc private func openLog() { NSWorkspace.shared.open(home.appendingPathComponent("run/v2t.log")) }

    @objc private func toggleStartAtLogin() {
        let next = !LoginItem.isEnabled()
        _ = LoginItem.setEnabled(next) { appendLog($0) }
        rendered = ""
        render()
    }

    @objc private func installEngineFromMenu() { runEngineInstall() }

    private func runEngineInstall() {
        guard !installingEngine else { return }
        if pythonExecutable != nil {
            engineInstallError = nil
            rendered = ""
            render()
            return
        }
        installingEngine = true
        engineInstallError = nil
        engineInstallStatus = "Preparing engine install…"
        rendered = ""
        render()
        appendLog("installing voice2text engine from menu app")
        let logPath = home.appendingPathComponent("run/v2t.log").path
        EngineInstaller.run(
            logPath: logPath,
            onProgress: { [weak self] status in
                guard let self else { return }
                self.engineInstallStatus = status
                self.rendered = ""
                self.render()
            },
            onComplete: { [weak self] error in
                guard let self else { return }
                self.installingEngine = false
                if let error {
                    self.engineInstallError = error
                    self.appendLog("engine install failed: \(error)")
                } else if self.pythonExecutable == nil {
                    let message = "Install finished, but v2t was not found in ~/.local/share/uv/tools/voice2text."
                    self.engineInstallError = message
                    self.appendLog(message)
                } else {
                    self.engineInstallError = nil
                    self.engineInstallStatus = ""
                    self.appendLog("voice2text engine installed")
                    if self.phase == "no-engine" { self.phase = "off" }
                    self.configDate = nil
                    self.runConfig([])
                    let granted = self.microphoneGranted && AXIsProcessTrusted()
                    if granted && self.externalEngine == .none && self.engine == nil {
                        self.start()
                    }
                }
                self.rendered = ""
                self.render()
            }
        )
    }
    @objc private func openFeedback() {
        if let url = URL(string: "https://github.com/lucharo/voice2text/issues/new") { NSWorkspace.shared.open(url) }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

/// Near the text cursor is the default: a speech bubble beside the focused text
/// box, pointing at the caret. A tall pane with no caret (a Ghostty split) gets
/// the pill at its bottom instead.
enum PillStyle: String, CaseIterable {
    case cursorBubble = "caret", compactBottom = "bottom", off

    var title: String {
        switch self {
        case .cursorBubble: "Near text cursor (default)"
        case .compactBottom: "Bottom of screen"
        case .off: "Off"
        }
    }
}

/// Tracks accessibility switches (`AXManualAccessibility` for Electron apps,
/// `AXEnhancedUserInterface` for Chromium and Gecko browsers) turned on while
/// dictating so each is switched back off when idle or when v2t quits.
///
/// Electron and Chromium build their accessibility tree only for an assistive
/// client that asks, and only 2 s after the last request: each request restarts
/// the countdown (`electron_application.mm`, `enableScreenReaderCompleteModeAfterDelay`).
/// So each app is asked at most once, never on every read, or the tree never
/// arrives while the pill shows.
///
/// For Electron apps, `AXManualAccessibility` is held across back-to-back
/// dictations without re-writing `true` (avoiding both the 2 s warmup on bursts
/// and Electron 44's second-write `accessibility-support-changed` event, which
/// flips editors like VS Code into screen-reader mode), then switched back to
/// `false` after `manualHoldDuration` (60 s) idle or immediately on quit so
/// renderer and browser CPU return to baseline. For browsers,
/// `AXEnhancedUserInterface` is switched back off as soon as the dictation ends
/// because leaving it on slows tiling window managers such as Amethyst. Native
/// apps and apps whose text caret is already readable (including apps where
/// another assistive tool already enabled the tree) are skipped.
///
/// All state mutations are lock-protected and idle release writes run via `runRelease`
/// (a dedicated serial `releaseQueue` in production) so a hung browser's 1 s AX timeout
/// never stalls `Pill.followQueue` or a new recording start. Owned switches are persisted
/// to `run/pill-ax-owned.json` with each target's process start time so switches that time
/// out during Quit (or survive a crash) are restored on the next launch without touching
/// reused PIDs.
final class PillAccessibility {
    enum AppKind: Equatable { case electron, browser, other }
    enum BoolRead: Equatable { case value(Bool), unsupported, cannotComplete }
    enum WriteResult: Equatable { case ok, unsupported, cannotComplete }

    struct Target: Hashable {
        let pid: pid_t
        let attribute: String
    }

    struct PersistedSwitch: Codable, Equatable, Hashable {
        let pid: pid_t
        let attribute: String
        let startTimeMicros: UInt64
    }

    static let manualAttribute = "AXManualAccessibility"
    static let enhancedAttribute = "AXEnhancedUserInterface"
    static let manualHoldDuration: TimeInterval = 60
    static let retryInterval: TimeInterval = 5
    static let maxReleaseRetries = 12

    private let readBool: (pid_t, String) -> BoolRead
    private let writeBool: (pid_t, String, Bool) -> WriteResult
    private let isRunning: (pid_t) -> Bool
    private let isVoiceOverEnabled: () -> Bool
    private let now: () -> TimeInterval
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let processStartTime: (pid_t) -> UInt64?
    private let runRelease: (@escaping () -> Void) -> Void

    private let lock = NSLock()
    private let persistLock = NSLock()
    private var loadPersisted: () -> [PersistedSwitch]
    private var savePersisted: ([PersistedSwitch]) -> Void
    private var lastSavedPersisted: [PersistedSwitch] = []
    /// Tracks whether `configureStore(url:)` already staged disk entries into `unreleased`.
    private var stagedPersisted = false

    private struct PendingRelease {
        var remaining: Int
        var retryAt: TimeInterval
    }

    /// Apps touched in the current dictation, and which switches v2t owns there.
    private var asked: [pid_t: Set<String>] = [:]
    /// Electron apps whose AXManualAccessibility v2t is holding across back-to-back
    /// dictations, mapped to the monotonic deadline when each releases if idle.
    private var heldManual: [pid_t: TimeInterval] = [:]
    /// Switches whose off-write timed out (a busy or hung app), mapped to remaining
    /// release attempts (1 initial + `maxReleaseRetries` retries, 60 s cap) and next retry time.
    private var unreleased: [Target: PendingRelease] = [:]
    /// Targets whose off-write is currently executing outside `lock` on `releaseQueue`.
    private var inFlightRelease: Set<Target> = []
    /// Targets whose provisional on-write is currently executing outside `lock` on `followQueue`.
    /// Persisted immediately for crash recovery, and skipped by concurrent `release()` until the
    /// on-write returns so a premature `false` never races ahead of an in-flight `true`.
    private var inFlightEnable: Set<Target> = []
    /// Process start timestamps (microseconds) captured when ownership begins, guarding
    /// persisted restore entries against PID reuse.
    private var startTimes: [pid_t: UInt64] = [:]
    /// Bumped whenever a PID starts a new dictation so an in-flight off-write from an
    /// earlier dictation cannot clobber the new dictation's tracking state.
    private var pidGeneration: [pid_t: Int] = [:]
    /// Bumped whenever an off-write completes for a PID so stale AX reads cannot
    /// commit an already-readable marker (`asked[pid] = []`) after the switch turned off.
    private var releaseVersion: [pid_t: Int] = [:]
    /// PIDs whose off-write finished during the current active dictation; the first
    /// `noteReadable` after it skips locking out `asked[pid] = []` so a caret measured
    /// before the off-write landed cannot block re-enabling on the next poll.
    private var activeSessionReleases: Set<pid_t> = []
    /// Browsers whose AXEnhancedUserInterface on-write timed out: confirmed on the next poll.
    private var unconfirmedEnhanced: Set<pid_t> = []
    private var active = false
    private var sessionGeneration = 0
    private var timerGeneration = 0

    init(
        readBool: @escaping (pid_t, String) -> BoolRead,
        writeBool: @escaping (pid_t, String, Bool) -> WriteResult,
        isRunning: @escaping (pid_t) -> Bool,
        isVoiceOverEnabled: @escaping () -> Bool,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        scheduleRetry: @escaping (TimeInterval, @escaping () -> Void) -> Void,
        processStartTime: @escaping (pid_t) -> UInt64? = { _ in nil },
        loadPersisted: @escaping () -> [PersistedSwitch] = { [] },
        savePersisted: @escaping ([PersistedSwitch]) -> Void = { _ in },
        runRelease: @escaping (@escaping () -> Void) -> Void = { $0() }
    ) {
        self.readBool = readBool
        self.writeBool = writeBool
        self.isRunning = isRunning
        self.isVoiceOverEnabled = isVoiceOverEnabled
        self.now = now
        self.schedule = scheduleRetry
        self.processStartTime = processStartTime
        self.loadPersisted = loadPersisted
        self.savePersisted = savePersisted
        self.runRelease = runRelease
    }

    static func liveProcessStartTime(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    static func fileStore(at url: URL) -> (load: () -> [PersistedSwitch], save: ([PersistedSwitch]) -> Void) {
        let load: () -> [PersistedSwitch] = {
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode([PersistedSwitch].self, from: data)
            else { return [] }
            return decoded
        }
        let save: ([PersistedSwitch]) -> Void = { entries in
            if entries.isEmpty {
                unlink(url.path)
                return
            }
            guard let data = try? JSONEncoder().encode(entries) else { return }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp")
            let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0 else { return }
            fchmod(fd, 0o600)
            let wrote = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                return write(fd, base, raw.count) == raw.count
            }
            close(fd)
            if wrote {
                rename(tmp.path, url.path)
            } else {
                unlink(tmp.path)
            }
        }
        return (load, save)
    }

    static func live(on releaseQueue: DispatchQueue, storeURL: URL? = nil) -> PillAccessibility {
        let store = storeURL.map(Self.fileStore(at:))
        return PillAccessibility(
            readBool: { pid, attribute in
                var value: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), attribute as CFString, &value)
                switch err {
                case .success:
                    return .value((value as? Bool) ?? (value as? NSNumber)?.boolValue ?? false)
                case .cannotComplete:
                    return .cannotComplete
                default:
                    return .unsupported
                }
            },
            writeBool: { pid, attribute, on in
                let err = AXUIElementSetAttributeValue(
                    AXUIElementCreateApplication(pid), attribute as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
                switch err {
                case .success: return .ok
                case .cannotComplete: return .cannotComplete
                default: return .unsupported
                }
            },
            isRunning: { NSRunningApplication(processIdentifier: $0) != nil },
            isVoiceOverEnabled: { NSWorkspace.shared.isVoiceOverEnabled },
            now: { ProcessInfo.processInfo.systemUptime },
            scheduleRetry: { delay, work in releaseQueue.asyncAfter(deadline: .now() + delay, execute: work) },
            processStartTime: Self.liveProcessStartTime(_:),
            loadPersisted: store?.load ?? { [] },
            savePersisted: store?.save ?? { _ in },
            runRelease: { work in releaseQueue.async(execute: work) }
        )
    }

    /// Attaches the persistent store at `url` (e.g. `V2T_HOME/run/pill-ax-owned.json`)
    /// once the app knows its home directory, staging surviving previous-launch entries
    /// directly into `unreleased` (pure local JSON + `proc_pidinfo`, zero AX I/O) so
    /// early recordings merge with them and inherit prior-ownership handling automatically.
    func configureStore(url: URL) {
        let store = Self.fileStore(at: url)
        let saved = store.load()
        let voiceOver = isVoiceOverEnabled()
        let liveEntries: [PersistedSwitch] = voiceOver ? [] : saved.filter { entry in
            isRunning(entry.pid)
                && entry.startTimeMicros != 0
                && processStartTime(entry.pid) == entry.startTimeMicros
        }
        let currentTime = now()
        persistLock.lock()
        lock.lock()
        loadPersisted = store.load
        savePersisted = store.save
        stagedPersisted = true
        lastSavedPersisted = saved
        for entry in liveEntries {
            let target = Target(pid: entry.pid, attribute: entry.attribute)
            if unreleased[target] == nil
                && !(asked[entry.pid]?.contains(entry.attribute) ?? false)
                && !inFlightEnable.contains(target)
                && !inFlightRelease.contains(target)
            {
                unreleased[target] = PendingRelease(remaining: Self.maxReleaseRetries + 1, retryAt: currentTime)
            }
            startTimes[entry.pid] = entry.startTimeMicros
        }
        lock.unlock()
        persistLock.unlock()
    }

    /// Starts a new dictation session and returns its generation token so any
    /// delayed `followQueue` read from an earlier dictation (or a dictation whose
    /// `release` already ran) is ignored rather than leaking an enabled AX switch.
    @discardableResult
    func beginSession() -> Int {
        lock.lock()
        sessionGeneration += 1
        active = true
        timerGeneration += 1
        activeSessionReleases = []
        let gen = sessionGeneration
        lock.unlock()
        return gen
    }

    /// Restores switches left on disk after a timed-out Quit (or crash), dropping
    /// any PID that exited or was reused (mismatched process start time), and queues
    /// the remaining switches for release on `releaseQueue`.
    func restorePersisted() {
        let (alreadyStaged, loader): (Bool, () -> [PersistedSwitch]) = {
            lock.lock()
            defer { lock.unlock() }
            return (stagedPersisted, loadPersisted)
        }()
        if alreadyStaged {
            let voiceOver = isVoiceOverEnabled()
            var shouldDrain = false
            lock.lock()
            if voiceOver {
                heldManual = [:]
                unreleased = [:]
                startTimes = [:]
            }
            shouldDrain = !active && unreleased.values.contains { $0.remaining > 0 }
            lock.unlock()
            flushPersisted(force: true)
            if shouldDrain {
                runRelease { [weak self] in self?.drainDueReleases(immediate: false, scheduleNext: true) }
            }
            return
        }
        let saved = loader()
        guard !saved.isEmpty else { return }
        if isVoiceOverEnabled() {
            flushPersisted(force: true)
            return
        }
        var liveEntries: [PersistedSwitch] = []
        for entry in saved {
            guard isRunning(entry.pid),
                  entry.startTimeMicros != 0,
                  processStartTime(entry.pid) == entry.startTimeMicros
            else { continue }
            liveEntries.append(entry)
        }
        let currentTime = now()
        var shouldDrain = false
        lock.lock()
        for entry in liveEntries {
            let target = Target(pid: entry.pid, attribute: entry.attribute)
            if unreleased[target] == nil
                && !(asked[entry.pid]?.contains(entry.attribute) ?? false)
                && !inFlightEnable.contains(target)
                && !inFlightRelease.contains(target)
            {
                unreleased[target] = PendingRelease(remaining: Self.maxReleaseRetries + 1, retryAt: currentTime)
            }
            if entry.startTimeMicros != 0 {
                startTimes[entry.pid] = entry.startTimeMicros
            }
        }
        shouldDrain = !active && unreleased.values.contains { $0.remaining > 0 }
        lock.unlock()
        // Force a disk sync so dead/reused entries are pruned immediately even if none remain.
        flushPersisted(force: true)
        if shouldDrain {
            runRelease { [weak self] in self?.drainDueReleases(immediate: false, scheduleNext: true) }
        }
    }

    private func isSameProcess(_ pid: pid_t, expectedStart: UInt64?) -> Bool {
        guard isRunning(pid) else { return false }
        if let expectedStart, expectedStart != 0 {
            return processStartTime(pid) == expectedStart
        }
        return true
    }

    /// Unified PID-identity guard: if we hold any prior state (`heldManual`, `unreleased`,
    /// or `asked`) for `pid` with a captured start time that no longer matches the live
    /// process, prune that stale ownership before reusing holds or reclaiming targets.
    private func pruneIfReplaced(_ pid: pid_t) {
        let expectedStart: UInt64? = {
            lock.lock()
            defer { lock.unlock() }
            guard let start = startTimes[pid], start != 0 else { return nil }
            let hasOwned = heldManual[pid] != nil
                || !(asked[pid]?.isEmpty ?? true)
                || unreleased.keys.contains(where: { $0.pid == pid })
            return hasOwned ? start : nil
        }()
        guard let expectedStart, !isSameProcess(pid, expectedStart: expectedStart) else { return }
        lock.lock()
        // Re-check under lock in case startTimes[pid] was already updated.
        if startTimes[pid] == expectedStart {
            pruneReplacedPIDLocked(pid)
        }
        lock.unlock()
        flushPersisted()
    }

    private func pruneReplacedPIDLocked(_ pid: pid_t) {
        asked.removeValue(forKey: pid)
        heldManual.removeValue(forKey: pid)
        unconfirmedEnhanced.remove(pid)
        for target in unreleased.keys where target.pid == pid {
            unreleased.removeValue(forKey: target)
        }
        pruneStartTimeLocked(pid: pid)
    }

    /// Keeps an active dictation from triggering idle releases and promotes any
    /// switch v2t already owns for `pid`, without enabling new switches or marking
    /// an unowned pid as already readable.
    func noteActive(pid: pid_t, session: Int? = nil) {
        updateActiveState(pid: pid, session: session, markReadableIfUnowned: false)
    }

    /// Called when `readFocus` already measured a caret without needing to flip an
    /// accessibility switch. Keeps any owned switch alive, clears any unconfirmed
    /// browser write, and records an unowned pid as already readable (`asked[pid] = []`)
    /// so a later non-caret poll (empty rich field or blur) in the same dictation
    /// cannot write `AXManualAccessibility` and take ownership from another
    /// assistive tool that already enabled the app's tree.
    func noteReadable(pid: pid_t, session: Int? = nil) {
        updateActiveState(pid: pid, session: session, markReadableIfUnowned: true)
    }

    private func updateActiveState(pid: pid_t, session: Int?, markReadableIfUnowned: Bool) {
        pruneIfReplaced(pid)
        let voiceOver = isVoiceOverEnabled()
        lock.lock()
        if let session, session != sessionGeneration || !active {
            lock.unlock()
            return
        }
        active = true
        timerGeneration += 1
        pidGeneration[pid, default: 0] += 1
        if voiceOver {
            heldManual = [:]
            unreleased = [:]
            unconfirmedEnhanced = []
            startTimes = [:]
            lock.unlock()
            flushPersisted()
            return
        }
        let hasInFlightRelease = inFlightRelease.contains(where: { $0.pid == pid })
        let hadRecentRelease = activeSessionReleases.remove(pid) != nil
        if !hasInFlightRelease && !hadRecentRelease {
            if heldManual.removeValue(forKey: pid) != nil {
                asked[pid, default: []].insert(Self.manualAttribute)
            }
            let manualTarget = Target(pid: pid, attribute: Self.manualAttribute)
            if unreleased.removeValue(forKey: manualTarget) != nil {
                asked[pid, default: []].insert(Self.manualAttribute)
            }
            let enhancedTarget = Target(pid: pid, attribute: Self.enhancedAttribute)
            if unreleased.removeValue(forKey: enhancedTarget) != nil {
                asked[pid, default: []].insert(Self.enhancedAttribute)
            }
        }
        if markReadableIfUnowned {
            unconfirmedEnhanced.remove(pid)
            // Atomically guard against an off-write (including a timed-out one that may have
            // applied) that is in flight or completed during this session: skipping promotion
            // and `asked[pid] = []` keeps any recovery record intact and lets the next poll
            // confirm or re-enable accessibility if the switch turned off.
            if asked[pid] == nil && !hadRecentRelease && !hasInFlightRelease {
                asked[pid] = []
            }
        }
        lock.unlock()
        flushPersisted()
    }

    /// Routes one `readFocus` outcome for `pid`:
    /// - `caretMeasured`: a caret was measured, so skip requesting and record unowned pids as already readable.
    /// - `nonText`: focus is on a button/control; pause idle releases and keep holds alive without requesting or locking out a later text-field poll.
    /// - otherwise: no caret was measured yet (cold or partial-AX Electron/browser, Gecko marker-field, or nil focus); request accessibility lazily.
    func handleFocus(pid: pid_t, caretMeasured: Bool, nonText: Bool = false, kind: @autoclosure () -> AppKind, session: Int? = nil) {
        if caretMeasured {
            noteReadable(pid: pid, session: session)
        } else if nonText {
            noteActive(pid: pid, session: session)
        } else {
            request(pid: pid, kind: kind(), session: session)
        }
    }

    func request(pid: pid_t, kind: @autoclosure () -> AppKind, session: Int? = nil) {
        pruneIfReplaced(pid)
        let voiceOver = isVoiceOverEnabled()
        var shouldConfirmEnhanced = false
        var shouldProceed = false
        var requestGen = 0
        lock.lock()
        if let session, session != sessionGeneration || !active {
            lock.unlock()
            return
        }
        active = true
        timerGeneration += 1
        pidGeneration[pid, default: 0] += 1
        requestGen = sessionGeneration
        if voiceOver {
            asked[pid] = []
            heldManual = [:]
            unreleased = [:]
            unconfirmedEnhanced = []
            startTimes = [:]
        } else if inFlightRelease.contains(where: { $0.pid == pid }) {
            // An off-write for this exact PID is currently executing on releaseQueue:
            // wait for it to finish rather than racing a fresh true write against it.
            shouldProceed = false
        } else if unconfirmedEnhanced.contains(pid) {
            shouldConfirmEnhanced = true
        } else if asked[pid] != nil {
            shouldProceed = false
        } else if heldManual.removeValue(forKey: pid) != nil {
            // Still holding AXManualAccessibility from a recent dictation: reuse it
            // without re-writing true (avoids restarting Electron's 2 s countdown or
            // emitting accessibility-support-changed on Electron 44 / VS Code).
            asked[pid] = [Self.manualAttribute]
        } else {
            shouldProceed = true
        }
        lock.unlock()
        flushPersisted()
        if shouldConfirmEnhanced {
            confirmEnhanced(pid, requestGen: requestGen)
            return
        }
        guard shouldProceed else { return }
        let resolvedKind = kind()
        if resolvedKind == .browser {
            requestEnhanced(pid, requestGen: requestGen)
            return
        }
        requestManual(pid, isElectron: resolvedKind == .electron, requestGen: requestGen)
    }

    private func requestManual(_ pid: pid_t, isElectron: Bool, requestGen: Int) {
        let target = Target(pid: pid, attribute: Self.manualAttribute)
        let (hadUnreleased, expectedStart, startReleaseVersion): (Bool, UInt64?, Int) = {
            lock.lock()
            defer { lock.unlock() }
            return (unreleased[target] != nil, startTimes[pid], releaseVersion[pid] ?? 0)
        }()
        if hadUnreleased {
            if !isSameProcess(pid, expectedStart: expectedStart) {
                lock.lock()
                pruneReplacedPIDLocked(pid)
                lock.unlock()
                flushPersisted()
            } else {
                // Prior release timed out (and may not have applied); Electron 44's
                // AXManualAccessibility getter returns false even while its scoped
                // mode is active (0x60f != 0xf in electron_application.mm), so flush
                // false first to avoid stacking a second true onto an active mode or
                // pending 2 s timer (where a short <2 s dictation's single false would
                // only cancel the timer and leave the active scoped mode stuck on).
                if writeBool(pid, Self.manualAttribute, false) == .cannotComplete {
                    return
                }
                lock.lock()
                unreleased.removeValue(forKey: target)
                let stillActive = sessionGeneration == requestGen && active
                lock.unlock()
                flushPersisted()
                guard stillActive else { return }
            }
        }
        let readResult = readBool(pid, Self.manualAttribute)
        switch readResult {
        case .cannotComplete:
            // Busy app: retry on the next follow poll rather than blocking recording start
            // for a second AX timeout.
            return
        case .value(true):
            // Already enabled (e.g. Electron's app.setAccessibilitySupportEnabled(true)):
            // leave it alone, unless a release completed concurrently during the read.
            lock.lock()
            if sessionGeneration == requestGen && active
                && (releaseVersion[pid] ?? 0) == startReleaseVersion
                && !inFlightRelease.contains(where: { $0.pid == pid })
            {
                asked[pid] = []
            }
            lock.unlock()
        case .value(false):
            // Not repeated even when the reply times out: a busy Electron app (Slack just
            // launched) may have applied it, and a repeat restarts its 2 s countdown.
            writeManualTrue(pid, requestGen: requestGen, startReleaseVersion: startReleaseVersion)
        case .unsupported:
            // Native apps reject AXManualAccessibility; Electron apps without a readable
            // getter still accept the write.
            guard isElectron else {
                lock.lock()
                if sessionGeneration == requestGen && active
                    && (releaseVersion[pid] ?? 0) == startReleaseVersion
                    && !inFlightRelease.contains(where: { $0.pid == pid })
                {
                    asked[pid] = []
                }
                lock.unlock()
                return
            }
            writeManualTrue(pid, requestGen: requestGen, startReleaseVersion: startReleaseVersion)
        }
    }

    /// Persists provisional ownership BEFORE writing `AXManualAccessibility = true` so a
    /// crash or force-quit mid-write still leaves a recovery record, drops it on definitive
    /// rejection, and schedules cleanup if `release()` raced while the write was in flight.
    private func writeManualTrue(_ pid: pid_t, requestGen: Int, startReleaseVersion: Int) {
        let target = Target(pid: pid, attribute: Self.manualAttribute)
        let start = processStartTime(pid)
        lock.lock()
        guard sessionGeneration == requestGen && active,
              (releaseVersion[pid] ?? 0) == startReleaseVersion,
              !inFlightRelease.contains(where: { $0.pid == pid })
        else {
            lock.unlock()
            return
        }
        inFlightEnable.insert(target)
        if let start { startTimes[pid] = start }
        lock.unlock()
        flushPersisted()

        let result = writeBool(pid, Self.manualAttribute, true)
        let owned = result == .ok || result == .cannotComplete
        var needsLateRelease = false
        lock.lock()
        inFlightEnable.remove(target)
        let stillActive = sessionGeneration == requestGen && active
        if !owned {
            if stillActive { asked[pid] = [] }
            pruneStartTimeLocked(pid: pid)
        } else if stillActive {
            asked[pid, default: []].insert(Self.manualAttribute)
        } else {
            // `release()` ran while this true-write was in flight: clean it up now that true finished.
            if !isVoiceOverEnabled() {
                unreleased[target] = PendingRelease(remaining: Self.maxReleaseRetries + 1, retryAt: now())
                needsLateRelease = true
            } else {
                pruneStartTimeLocked(pid: pid)
            }
        }
        lock.unlock()
        flushPersisted()
        if needsLateRelease {
            runRelease { [weak self] in self?.drainDueReleases(immediate: false, scheduleNext: true) }
        }
    }

    private func requestEnhanced(_ pid: pid_t, requestGen: Int) {
        let target = Target(pid: pid, attribute: Self.enhancedAttribute)
        let (rawOwnedFromPrior, expectedStart, startReleaseVersion): (Bool, UInt64?, Int) = {
            lock.lock()
            defer { lock.unlock() }
            return (unreleased[target] != nil, startTimes[pid], releaseVersion[pid] ?? 0)
        }()
        var ownedFromPrior = rawOwnedFromPrior
        if ownedFromPrior && !isSameProcess(pid, expectedStart: expectedStart) {
            ownedFromPrior = false
            lock.lock()
            pruneReplacedPIDLocked(pid)
            lock.unlock()
            flushPersisted()
        }
        // Only a switch read as off (or already owned by v2t) is v2t's to turn on and later
        // off: an unreadable one may belong to another assistive app, so it is read again next time.
        guard case .value(let on) = readBool(pid, Self.enhancedAttribute) else { return }
        if on {
            let start = ownedFromPrior ? processStartTime(pid) : nil
            lock.lock()
            guard sessionGeneration == requestGen && active,
                  (releaseVersion[pid] ?? 0) == startReleaseVersion,
                  !inFlightRelease.contains(where: { $0.pid == pid })
            else {
                lock.unlock()
                return
            }
            if ownedFromPrior {
                unreleased.removeValue(forKey: target)
                asked[pid] = [Self.enhancedAttribute]
                if let start { startTimes[pid] = start }
            } else {
                asked[pid] = []
            }
            lock.unlock()
            flushPersisted()
            return
        }
        let start = processStartTime(pid)
        lock.lock()
        guard sessionGeneration == requestGen && active,
              (releaseVersion[pid] ?? 0) == startReleaseVersion,
              !inFlightRelease.contains(where: { $0.pid == pid })
        else {
            lock.unlock()
            return
        }
        inFlightEnable.insert(target)  // v2t's from here, even if the write below times out after applying
        unreleased.removeValue(forKey: target)
        if let start { startTimes[pid] = start }
        lock.unlock()
        flushPersisted()
        // Chromium answers an error to this write even though it applies it, so
        // only a timeout leaves it unknown; the next read checks it.
        let result = writeBool(pid, Self.enhancedAttribute, true)
        var needsLateRelease = false
        lock.lock()
        inFlightEnable.remove(target)
        let stillActive = sessionGeneration == requestGen && active
        if stillActive {
            asked[pid, default: []].insert(Self.enhancedAttribute)
            if result == .cannotComplete {
                unconfirmedEnhanced.insert(pid)
            }
        } else if !isVoiceOverEnabled() {
            unreleased[target] = PendingRelease(remaining: Self.maxReleaseRetries + 1, retryAt: now())
            needsLateRelease = true
        } else {
            pruneStartTimeLocked(pid: pid)
        }
        lock.unlock()
        flushPersisted()
        if needsLateRelease {
            runRelease { [weak self] in self?.drainDueReleases(immediate: false, scheduleNext: true) }
        }
    }

    /// After a timed-out write: switch AXEnhancedUserInterface on if it did not
    /// take, without repeating a write that did (each restarts the 2 s countdown).
    private func confirmEnhanced(_ pid: pid_t, requestGen: Int) {
        let target = Target(pid: pid, attribute: Self.enhancedAttribute)
        guard case .value(let on) = readBool(pid, Self.enhancedAttribute) else { return }
        if on {
            lock.lock()
            unconfirmedEnhanced.remove(pid)
            lock.unlock()
            return
        }
        lock.lock()
        guard sessionGeneration == requestGen && active else {
            lock.unlock()
            return
        }
        asked[pid]?.remove(Self.enhancedAttribute)
        inFlightEnable.insert(target)
        lock.unlock()
        let result = writeBool(pid, Self.enhancedAttribute, true)
        var needsLateRelease = false
        lock.lock()
        inFlightEnable.remove(target)
        let stillActive = sessionGeneration == requestGen && active
        if stillActive {
            asked[pid, default: []].insert(Self.enhancedAttribute)
            if result != .cannotComplete {
                unconfirmedEnhanced.remove(pid)
            }
        } else {
            unconfirmedEnhanced.remove(pid)
            if !isVoiceOverEnabled() {
                unreleased[target] = PendingRelease(remaining: Self.maxReleaseRetries + 1, retryAt: now())
                needsLateRelease = true
            } else {
                pruneStartTimeLocked(pid: pid)
            }
        }
        lock.unlock()
        flushPersisted()
        if needsLateRelease {
            runRelease { [weak self] in self?.drainDueReleases(immediate: false, scheduleNext: true) }
        }
    }

    /// Switch back off attributes v2t turned on once the dictation ends, holding
    /// Electron `AXManualAccessibility` for `manualHoldDuration` idle (unless
    /// `immediate: true`, used on app quit or switching the pill Off), and forget
    /// which apps were asked. Pass `synchronous: true` only on app quit so the
    /// off-writes and persistence flush before process exit.
    func release(immediate: Bool = false, synchronous: Bool = false) {
        let currentTime = now()
        let voiceOver = isVoiceOverEnabled()
        var shouldDrain = false
        lock.lock()
        active = false
        sessionGeneration += 1
        timerGeneration += 1
        activeSessionReleases = []
        for (pid, attributes) in asked {
            for attribute in attributes {
                if !immediate && attribute == Self.manualAttribute {
                    heldManual[pid] = currentTime + Self.manualHoldDuration
                } else {
                    unreleased[Target(pid: pid, attribute: attribute)] = PendingRelease(
                        remaining: Self.maxReleaseRetries + 1, retryAt: currentTime)
                }
            }
        }
        asked = [:]
        unconfirmedEnhanced = []
        if voiceOver {
            // VoiceOver now owns accessibility on every app: do not switch its flags off.
            heldManual = [:]
            unreleased = [:]
            startTimes = [:]
            lock.unlock()
            flushPersisted()
            return
        }
        collectDueHeldLocked(now: currentTime, immediate: immediate)
        shouldDrain = unreleased.values.contains { immediate || $0.remaining > 0 }
        lock.unlock()
        flushPersisted()

        if synchronous {
            drainDueReleases(immediate: immediate, scheduleNext: false)
        } else if shouldDrain {
            runRelease { [weak self] in self?.drainDueReleases(immediate: immediate, scheduleNext: true) }
        } else if !immediate {
            scheduleNextPass()
        }
    }

    private func runIdlePass() {
        let currentTime = now()
        if isVoiceOverEnabled() {
            lock.lock()
            if !active {
                heldManual = [:]
                unreleased = [:]
                startTimes = [:]
            }
            lock.unlock()
            flushPersisted()
            return
        }
        lock.lock()
        guard !active else { lock.unlock(); return }
        collectDueHeldLocked(now: currentTime, immediate: false)
        lock.unlock()
        flushPersisted()
        drainDueReleases(immediate: false, scheduleNext: true)
    }

    private func collectDueHeldLocked(now currentTime: TimeInterval, immediate: Bool) {
        for (pid, deadline) in heldManual where immediate || deadline <= currentTime {
            heldManual.removeValue(forKey: pid)
            unreleased[Target(pid: pid, attribute: Self.manualAttribute)] = PendingRelease(
                remaining: Self.maxReleaseRetries + 1, retryAt: currentTime)
        }
    }

    private func drainDueReleases(immediate: Bool, scheduleNext: Bool) {
        // Track targets already attempted in this single pass so an immediate flush
        // (Quit or Pill-Off) tries each target at most once per pass.
        var attemptedInPass: Set<Target> = []
        while true {
            let currentTime = now()
            var picked: (target: Target, pending: PendingRelease, gen: Int, expectedStart: UInt64?)?
            lock.lock()
            if !immediate && active {
                lock.unlock()
                return
            }
            let targets = unreleased.keys.sorted { ($0.pid, $0.attribute) < ($1.pid, $1.attribute) }
            for target in targets {
                guard !attemptedInPass.contains(target),
                      !inFlightRelease.contains(target),
                      let pending = unreleased[target],
                      immediate || (pending.remaining > 0 && pending.retryAt <= currentTime)
                else { continue }
                inFlightRelease.insert(target)
                picked = (target, pending, pidGeneration[target.pid] ?? 0, startTimes[target.pid])
                break
            }
            lock.unlock()
            guard let (target, pending, gen, expectedStart) = picked else { break }
            attemptedInPass.insert(target)

            if isVoiceOverEnabled() {
                lock.lock()
                inFlightRelease.remove(target)
                heldManual = [:]
                unreleased = [:]
                startTimes = [:]
                lock.unlock()
                flushPersisted()
                return
            }

            // Validate both liveness and captured process start time so a retained target
            // whose PID was reused in-process is pruned without writing to the replacement app.
            let sameProcess = isSameProcess(target.pid, expectedStart: expectedStart)
            let result: WriteResult = sameProcess ? writeBool(target.pid, target.attribute, false) : .ok
            let retryTime = now()

            lock.lock()
            inFlightRelease.remove(target)
            let sameGeneration = (pidGeneration[target.pid] ?? 0) == gen
            // Any completed off-write — including a timed-out `.cannotComplete` that may have
            // applied before its reply timed out — invalidates concurrent pre-disable reads.
            releaseVersion[target.pid, default: 0] += 1
            if active {
                activeSessionReleases.insert(target.pid)
            }
            if sameGeneration {
                if !sameProcess || result != .cannotComplete {
                    unreleased.removeValue(forKey: target)
                    pruneStartTimeLocked(pid: target.pid)
                } else if !scheduleNext {
                    // Timed out during synchronous Quit: retain durable ownership for next launch.
                    unreleased[target] = PendingRelease(
                        remaining: max(0, pending.remaining - 1), retryAt: .infinity)
                } else if pending.remaining > 1 {
                    unreleased[target] = PendingRelease(
                        remaining: pending.remaining - 1, retryAt: retryTime + Self.retryInterval)
                } else {
                    // Hung app exceeded the idle retry cap: stop scheduling idle timers,
                    // but retain durable ownership and process identity for Quit / next launch.
                    unreleased[target] = PendingRelease(remaining: 0, retryAt: .infinity)
                }
            } else if !sameProcess || result != .cannotComplete {
                // New dictation started for this PID while our off-write was in flight and
                // disabled the switch (or the app exited): clear both unreleased and any
                // stale asked entry so the next follow poll can re-enable accessibility.
                unreleased.removeValue(forKey: target)
                asked[target.pid]?.remove(target.attribute)
                if asked[target.pid]?.isEmpty ?? false {
                    asked.removeValue(forKey: target.pid)
                }
                pruneStartTimeLocked(pid: target.pid)
            }
            lock.unlock()
            flushPersisted()
        }
        if scheduleNext {
            scheduleNextPass()
        }
    }

    private func pruneStartTimeLocked(pid: pid_t) {
        let stillOwned = !(asked[pid]?.isEmpty ?? true)
            || heldManual[pid] != nil
            || unreleased.keys.contains(where: { $0.pid == pid })
            || inFlightRelease.contains(where: { $0.pid == pid })
            || inFlightEnable.contains(where: { $0.pid == pid })
        if !stillOwned {
            startTimes.removeValue(forKey: pid)
        }
    }

    private func currentPersistedSnapshotLocked() -> [PersistedSwitch] {
        var liveTargets: Set<Target> = []
        for (pid, attrs) in asked {
            for attr in attrs { liveTargets.insert(Target(pid: pid, attribute: attr)) }
        }
        for pid in heldManual.keys {
            liveTargets.insert(Target(pid: pid, attribute: Self.manualAttribute))
        }
        for target in unreleased.keys {
            liveTargets.insert(target)
        }
        for target in inFlightRelease {
            liveTargets.insert(target)
        }
        for target in inFlightEnable {
            liveTargets.insert(target)
        }
        return liveTargets
            .sorted { ($0.pid, $0.attribute) < ($1.pid, $1.attribute) }
            .map { PersistedSwitch(pid: $0.pid, attribute: $0.attribute, startTimeMicros: startTimes[$0.pid] ?? 0) }
    }

    /// Serialises disk writes under `persistLock` (always acquired before `lock`) so
    /// concurrent `followQueue` and `releaseQueue` updates never reorder snapshots on disk.
    private func flushPersisted(force: Bool = false) {
        persistLock.lock()
        defer { persistLock.unlock() }
        lock.lock()
        let snapshot = currentPersistedSnapshotLocked()
        let saver = savePersisted
        let changed = force || snapshot != lastSavedPersisted
        if changed { lastSavedPersisted = snapshot }
        lock.unlock()
        if changed { saver(snapshot) }
    }

    private func scheduleNextPass() {
        let currentTime = now()
        var scheduleInfo: (delay: TimeInterval, gen: Int)?
        lock.lock()
        guard !active else { lock.unlock(); return }
        let earliestRetry = unreleased.values.filter { $0.remaining > 0 }.map(\.retryAt).min()
        let earliestHeld = heldManual.values.min()
        let earliest: TimeInterval?
        switch (earliestRetry, earliestHeld) {
        case let (r?, h?): earliest = min(r, h)
        case let (r?, nil): earliest = r
        case let (nil, h?): earliest = h
        case (nil, nil): earliest = nil
        }
        if let earliest {
            let delay = max(0, earliest - currentTime)
            timerGeneration += 1
            scheduleInfo = (delay, timerGeneration)
        }
        lock.unlock()
        guard let (delay, gen) = scheduleInfo else { return }
        schedule(delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let valid = self.timerGeneration == gen && !self.active
            self.lock.unlock()
            guard valid else { return }
            self.runIdlePass()
        }
    }
    /// Electron apps ship "Electron Framework.framework" and take
    /// AXManualAccessibility; Chromium browsers ship "<Name> Framework.framework"
    /// and Gecko browsers ship the XUL library, and both take AXEnhancedUserInterface.
    static func appKind(bundleURL: URL?) -> AppKind {
        guard let bundle = bundleURL else { return .other }
        if FileManager.default.fileExists(atPath: bundle.appendingPathComponent("Contents/MacOS/XUL").path) { return .browser }
        let frameworks = (try? FileManager.default.contentsOfDirectory(atPath: bundle.appendingPathComponent("Contents/Frameworks").path)) ?? []
        if frameworks.contains("Electron Framework.framework") { return .electron }
        if frameworks.contains(where: { $0.hasSuffix(" Framework.framework") }) { return .browser }
        return .other
    }
}

/// Floats the pill over every app while the engine records, transcribes or
/// cleans up. The panel never becomes key and ignores the mouse, so focus,
/// and with it the paste, stays in the app the user is typing in.
final class Pill: NSObject {
    private var panel = Pill.makePanel()
    private let view = PillView()
    private var ticker: Timer?
    private var visible = false
    /// From the paste to the pill hiding: the caret has moved, so the bubble stays where the dictation was.
    private var frozen = false
    /// What the focused app reports: read when the recording starts, then again
    /// every `followInterval` while the pill shows, so it follows the caret.
    struct Focus: Equatable {
        var caret: NSRect?
        var box: NSRect?  // the focused element's frame
        var atStart = false  // nothing but line breaks before the caret: an empty field
        var editable = false  // a text field or rich editor: only these get an estimated caret
        var source = ""  // the app, the element's role and how the caret was found, for the log
    }
    private var focus = Focus()
    /// Twice a second: a moved caret or a click into another field brings the
    /// bubble along within half a second, for two accessibility reads a second.
    private static let followInterval: TimeInterval = 0.5
    /// Minimum gap between mid-dictation Space-loss rebuilds, so a Space that no
    /// window may join cannot cause a rebuild loop.
    static let rebuildCooldown: TimeInterval = 1.0
    private var follower: Timer?
    private var following = false  // a read in flight; a hung app skips polls, never stacks them
    private var dictating = false  // from recording until the pill is put away: accessibility to release
    private var followGeneration = 0  // bumped on hide and on a new recording: stale reads are dropped
    private var renewableAt: TimeInterval = -.infinity
    private var spaceObserver: NSObjectProtocol?
    private static let followQueue = DispatchQueue(label: "voice2text.pill.follow")
    private static let releaseQueue = DispatchQueue(label: "voice2text.pill.release")
    private var followQueue: DispatchQueue { Self.followQueue }
    private var target: NSRect?  // the caret the bubble's tail points at, real or estimated
    private var pane: NSRect?
    private var screen: NSScreen?
    private var initialFocusFallback: Timer?
    private var awaitingInitialFocus = false
    private var axSession: Int?
    var onUndo: (() -> Void)?
    var onLog: ((String) -> Void)?
    /// The menu bar icon's frame on screen: the engine's start and stop show under it.
    var anchor: (() -> NSRect?)?
    /// Peak opacity when visible; tests set 0 so real panels never flash on screen.
    var opacity: CGFloat = 1
    /// Injectable Space membership check, focus lookup, and monotonic clock for native tests.
    var isPanelOnActiveSpace: (NSPanel) -> Bool = { $0.isOnActiveSpace }
    var focusReader: (_ requestingAccessibility: Bool, _ session: Int?) -> Focus? = {
        Pill.readFocus(requestingAccessibility: $0, session: $1)
    }
    var initialFocusTimeout: TimeInterval = 0.08
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var panelNumber: Int { panel.windowNumber }
    var isPanelVisible: Bool { panel.isVisible }
    var panelIgnoresMouseEvents: Bool { panel.ignoresMouseEvents }
    private let undoButton = NSButton(title: "Undo", target: nil, action: nil)
    private let accessibilityTracker: PillAccessibility
    /// Optional style override for native tests launched with `-pillPlacement bottom`.
    var styleOverride: PillStyle?
    var style: PillStyle {
        get { styleOverride ?? (PillStyle(rawValue: UserDefaults.standard.string(forKey: "pillPlacement") ?? "") ?? .cursorBubble) }
        set {
            let previous = style
            if styleOverride != nil {
                styleOverride = newValue
            } else {
                UserDefaults.standard.set(newValue.rawValue, forKey: "pillPlacement")
            }
            hide()
            if newValue == .off {
                dictating = false
                axSession = nil
                accessibilityTracker.release(immediate: true)
            } else if previous == .cursorBubble && newValue != .cursorBubble {
                dictating = false
                axSession = nil
                accessibilityTracker.release(immediate: false)
            }
        }
    }

    /// Configures persistent AX-ownership recovery under `home/run/pill-ax-owned.json`
    /// and restores any switch left behind by a hung browser during a previous Quit.
    func configure(home: URL) {
        let storeURL = home.appendingPathComponent("run/pill-ax-owned.json")
        accessibilityTracker.configureStore(url: storeURL)
        Self.releaseQueue.async { [accessibilityTracker] in
            accessibilityTracker.restorePersisted()
        }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }

    convenience override init() {
        self.init(accessibility: Pill.accessibility)
    }

    init(accessibility: PillAccessibility) {
        self.accessibilityTracker = accessibility
        super.init()
        panel.contentView = view
        view.onSizeChange = { [weak self] in
            if self?.visible == true { self?.position() }
        }
        // Drawn as a light chip: an inline bezel reads as disabled in a panel
        // that is never key.
        undoButton.isBordered = false
        undoButton.wantsLayer = true
        undoButton.layer?.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        undoButton.layer?.cornerRadius = 11
        undoButton.attributedTitle = NSAttributedString(string: "Undo  ⌘Z", attributes: [
            .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
        ])
        undoButton.refusesFirstResponder = true
        undoButton.focusRingType = .none
        undoButton.target = self
        undoButton.action = #selector(undo)
        undoButton.isHidden = true
        view.addSubview(undoButton)
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.keepOnActiveSpace()
        }
    }

    deinit {
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
    }

    /// Replace the panel with a fresh one and destroy the old WindowServer window.
    /// Closing a macOS full-screen Space collapses an existing `.canJoinAllSpaces`
    /// panel onto a single desktop; a fresh panel joins every desktop and
    /// full-screen Space again (#46, #49).
    private func renewPanel() {
        let ignoresMouse = panel.ignoresMouseEvents
        autoreleasepool {
            let old = panel
            old.orderOut(nil)
            old.contentView = nil
            old.close()
            panel = Self.makePanel()
        }
        panel.ignoresMouseEvents = ignoresMouse
        panel.contentView = view
    }

    @objc private func undo() { onUndo?() }

    /// Keep the recording waveform when placement or transcript visibility changes.
    /// Words show only with the experimental `live_transcript` config key on.
    func update(phase: String, partial: String, notice: String = "", liveTranscript: Bool,
                lifecycle: (text: String, icon: PillView.StatusIcon)? = nil, handsFree: Bool = false,
                hotkeyName: String = "fn", done: String? = nil) {
        let dictationPhases: Set = ["recording", "transcribing", "cleaning", "cancelled", "delivering"]
        view.handsFree = phase == "recording" && handsFree
        view.hotkeyName = hotkeyName
        // The paste lands: the bubble stops following (the caret jumps) and stays put until the engine's next
        // status says what landed, then says so for a moment where the dictation was.
        if phase == "delivering" && visible && style != .off && view.phase != "status" {
            frozen = true
            view.needsDisplay = true
            return
        }
        if phase == "idle", let done, style != .off, visible, view.phase != "status" {
            frozen = true
            view.phase = "done"
            view.doneText = done
            undoButton.isHidden = true
            panel.ignoresMouseEvents = true
            position()  // its own width, and no tail: it no longer points at the caret
            view.needsDisplay = true
            return
        }
        if let lifecycle, !dictationPhases.contains(phase) {
            if dictating { dictating = false; axSession = nil; accessibilityTracker.release() }
            showStatus(lifecycle)
            return
        }
        if view.phase == "status" {  // the start or stop is over: put it away first
            hide()
            view.phase = "idle"
        }
        let recordingStarts = phase == "recording" && view.phase != "recording"
        if recordingStarts {
            frozen = false
            followGeneration += 1
            following = false
            initialFocusFallback?.invalidate()
            initialFocusFallback = nil
            awaitingInitialFocus = false
            focus = Focus()
            view.begin()
            hide()  // Undo reanchors and restores the selected style's full size.
        } else if phase != "recording" && awaitingInitialFocus {
            initialFocusFallback?.invalidate()
            initialFocusFallback = nil
            awaitingInitialFocus = false
        }
        let cleaningStarts = phase == "cleaning" && view.phase != "cleaning"
        // The engine says "delivering" just before it pastes: the bubble stops
        // following and fades out as the paste lands, still showing the cleanup.
        if phase != "delivering" { view.phase = phase }
        view.partial = liveTranscript && phase == "recording" ? partial : ""
        // the input changed under the recording ("Switched to …", #241): said over the words
        view.notice = phase == "recording" ? notice : ""
        undoButton.isHidden = phase != "cancelled"
        panel.ignoresMouseEvents = phase != "cancelled"
        let active = ["recording", "transcribing", "cleaning", "cancelled"].contains(phase)
        // Armed for any active phase, including one first seen mid-dictation (the menu
        // app opened while the engine was already transcribing).
        if active && style == .cursorBubble {
            if !dictating {
                dictating = true
                axSession = accessibilityTracker.beginSession()
            }
        } else if style != .cursorBubble && dictating {
            dictating = false
            axSession = nil
            accessibilityTracker.release(immediate: style == .off)
        }
        guard style != .off, active else {
            hide()
            frozen = false
            // Release once when dictation ends or when Pill is switched Off.
            if (!active || style == .off) && dictating {
                dictating = false
                axSession = nil
                accessibilityTracker.release(immediate: style == .off)
            }
            return
        }
        if recordingStarts && style == .cursorBubble {
            let session = accessibilityTracker.beginSession()
            axSession = session
            beginInitialFocusRead(generation: followGeneration, session: session)
            view.needsDisplay = true
            return
        }
        if !awaitingInitialFocus {
            if !visible { show(); log("shown") }
            else { position() }
        }
        if cleaningStarts && visible { startTicker() }  // the count's tenths start with the cleanup
        view.needsDisplay = true
    }

    /// Reads the initial caret off the main thread so a hung app or busy AX bridge never
    /// freezes the menu app on recording start (#48). Healthy apps resolve in milliseconds
    /// and open directly at the caret; if the read exceeds `initialFocusTimeout`, the pill
    /// shows immediately at the fallback position and repositions if the read finishes later.
    private func beginInitialFocusRead(generation: Int, session: Int) {
        awaitingInitialFocus = true
        following = true
        let reader = focusReader
        let fallback = Timer(timeInterval: initialFocusTimeout, repeats: false) { [weak self] _ in
            guard let self, self.followGeneration == generation, self.awaitingInitialFocus else { return }
            self.awaitingInitialFocus = false
            self.initialFocusFallback = nil
            guard self.style == .cursorBubble, self.view.phase == "recording", !self.visible else { return }
            self.show()
            self.log("shown")
        }
        RunLoop.main.add(fallback, forMode: .common)
        initialFocusFallback = fallback
        followQueue.async { [weak self] in
            let read = reader(true, session)
            DispatchQueue.main.async {
                guard let self, self.followGeneration == generation else { return }
                self.following = false
                self.initialFocusFallback?.invalidate()
                self.initialFocusFallback = nil
                let wasAwaiting = self.awaitingInitialFocus
                self.awaitingInitialFocus = false
                guard self.style == .cursorBubble, self.view.phase == "recording" else { return }
                if let read { self.focus = read }
                if !self.visible {
                    if wasAwaiting {
                        self.show()
                        self.log("shown")
                    }
                } else if read != nil {
                    if self.place() { self.position() }
                    self.keepOnActiveSpace()
                    self.log("moved")
                }
            }
        }
    }

    func push(level: Double) {
        if visible { view.push(level) }
    }

    /// The engine starting, loading a model, stopping or restarting, then "Ready" or
    /// "Stopped": a small chip under the menu bar icon (the bottom of the screen when
    /// the icon is hidden), whatever the pill's placement. Off hides this too.
    private func showStatus(_ lifecycle: (text: String, icon: PillView.StatusIcon)) {
        guard style != .off else { hide(); return }
        let changed = view.phase != "status" || view.statusText != lifecycle.text || view.statusIcon != lifecycle.icon
        view.phase = "status"
        view.statusText = lifecycle.text
        view.statusIcon = lifecycle.icon
        undoButton.isHidden = true
        panel.ignoresMouseEvents = true
        guard changed || !visible else { return }
        onLog?("pill status: \(lifecycle.text)")
        target = nil
        pane = nil
        view.style = .compactBottom
        let anchorFrame = anchor?()
        let location = anchorFrame.map { NSPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        screen = NSScreen.screens.first(where: { NSMouseInRect(location, $0.frame, false) }) ?? NSScreen.main
        if !visible { show() } else { position() }
        view.needsDisplay = true
    }

    /// A speech bubble up and to the right of the caret, its tail curling down-left
    /// at 45 degrees to just above it, so neither the caret nor the text beside it
    /// is covered (placed on a design surface, 2026-10-06). Without room above, it
    /// sits down and to the right instead. An empty field reports no caret, so one
    /// is assumed at its start; a box taller than 40% of the screen with no caret
    /// is a document or terminal pane, and the pill sits at its bottom centre.
    private func show() {
        guard view.phase == "status" ? screen != nil : place() else { return }
        renewableAt = -.infinity
        renewPanel()
        position()
        panel.invalidateShadow()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        visible = true
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = opacity }
        startTicker()
        let follower = Timer(timeInterval: Self.followInterval, repeats: true) { [weak self] _ in self?.follow() }
        RunLoop.main.add(follower, forMode: .common)
        self.follower = follower
    }

    /// If macOS dropped the visible panel off the active Space (e.g. switching to a
    /// full-screen app or another desktop mid-dictation), replace it immediately.
    @discardableResult
    func keepOnActiveSpace() -> Bool {
        guard visible, !isPanelOnActiveSpace(panel) else { return false }
        let currentTime = now()
        guard currentTime >= renewableAt else { return false }
        let oldID = panel.windowNumber
        renewPanel()
        position()
        panel.invalidateShadow()
        panel.alphaValue = opacity
        panel.orderFrontRegardless()
        if !isPanelOnActiveSpace(panel) {
            renewableAt = currentTime + Self.rebuildCooldown
        }
        log("rebuilt: was off the active space (from wid \(oldID))")
        return true
    }

    /// Animation frames at half the original 20 Hz history speed, with two-sample
    /// smoothing. Restarted when cleanup begins, so each frame lands half a tenth into
    /// the count's tenth: one a few milliseconds late still shows the next tenth.
    private func startTicker() {
        ticker?.invalidate()
        let interval = 2.0 / 20
        let ticker = Timer(fire: Date(timeIntervalSinceNow: interval / 2), interval: interval, repeats: true) { [weak self] _ in
            self?.view.tick()
        }
        RunLoop.main.add(ticker, forMode: .common)
        self.ticker = ticker
    }

    /// Re-read the focus off the main thread (a hung app would block it for an AX
    /// timeout) and move the bubble when the caret or the field changed. The
    /// Undo chip stays put: it belongs to the dictation just cancelled.
    private func follow() {
        guard visible else { return }
        keepOnActiveSpace()
        guard !following, !frozen, view.phase != "cancelled", view.phase != "status", view.phase != "done",
              style == .cursorBubble else { return }
        following = true
        let generation = followGeneration
        let session = axSession
        let reader = focusReader
        followQueue.async { [weak self] in
            let read = reader(true, session)  // nil: the lookup failed, which is not a move
            DispatchQueue.main.async {
                guard let self, generation == self.followGeneration else { return }
                self.following = false
                // a stop that turned the bubble into a status pill meanwhile keeps it under the icon
                guard let now = read, self.visible, !self.frozen, self.view.phase != "cancelled",
                      self.view.phase != "status", now != self.focus
                else { return }
                self.focus = now
                if self.place() { self.position() }
                self.keepOnActiveSpace()
                self.log("moved")
            }
        }
    }

    /// Where the bubble anchors for the current focus: the screen, the caret
    /// (real or assumed), or a tall pane. False when there is no screen.
    @discardableResult
    private func place() -> Bool {
        let style = style
        let location = (focus.caret ?? focus.box).map { NSPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(location, $0.frame, false) }) ?? NSScreen.main
        else { return false }
        self.screen = screen
        target = nil
        pane = nil
        if style == .cursorBubble {
            let tall = focus.box.map { $0.height > screen.visibleFrame.height * 0.4 } ?? true
            if let caret = focus.caret {
                target = caret
            } else if let box = focus.box, !tall, focus.editable {
                // A one-line caret's height, centred, at the start of an empty field.
                target = NSRect(x: focus.atStart ? box.minX + 16 : box.midX, y: box.midY - 9, width: 1, height: 18)
            } else if tall {
                pane = focus.box  // a terminal or document pane: its bottom
            }  // anything else not editable (page text, a label): the bottom of the screen
        }
        view.style = style == .cursorBubble && target == nil ? .compactBottom : style
        return true
    }

    private func position() {
        let screen = self.screen.flatMap { current in
            NSScreen.screens.first(where: { $0 == current })
        } ?? NSScreen.main
        guard let screen else { return }
        self.screen = screen
        let area = screen.visibleFrame
        var size = view.phase == "cancelled" ? NSSize(width: 214, height: 34) : view.compactSize
        size.width = min(size.width, area.width - 16)
        let top = min(area.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
        var x: CGFloat, y: CGFloat
        view.tailBelow = true
        // The tail tip sits 8 pt right of the caret and 8 pt clear of it.
        var tipX: CGFloat?
        if let target {
            let tail = view.hasTail ? 0 : PillView.tail  // keep the body still when the tail goes
            tipX = target.midX + 8
            x = tipX! - PillView.tipInset
            y = target.maxY + 8 + tail
            if y + size.height > top - 8 {  // no room above: down and to the right
                y = target.minY - 8 - tail - size.height
                view.tailBelow = false
            }
        } else if view.phase == "status", let icon = anchor?(), NSMouseInRect(NSPoint(x: icon.midX, y: icon.midY), screen.frame, false) {
            x = icon.midX - size.width / 2
            y = icon.minY - 6 - size.height
        } else {
            let base = pane.map { area.intersection($0) }.flatMap { $0.isEmpty ? nil : $0 } ?? area
            x = base.midX - size.width / 2
            y = base.minY + 20
        }
        x = min(max(x, area.minX + 8), area.maxX - size.width - 8)
        y = min(max(y, area.minY + 8), top - size.height - 8)
        // The tail's base, as far along the pill capsule as keeps its tip on the caret after clamping.
        let bodyWidth = min(view.pillBodyWidth, size.width)
        view.tailX = min(max((tipX ?? (x + bodyWidth / 2)) - x + PillView.tail + 3, PillView.tail + 9),
                         max(PillView.tail + 9, bodyWidth - 12))
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
        undoButton.frame = NSRect(x: size.width - 92, y: 6, width: 80, height: 22)
        panel.invalidateShadow()
    }

    /// The insertion caret where the focused app exposes it, else the focused
    /// element's frame (in a terminal such as Ghostty, the split being typed in),
    /// in Cocoa coordinates. One focused-element lookup, so a hung app blocks the
    /// main thread for one AX timeout, not two.
    /// Reads the current text caret or focused field off the main thread for popups
    /// anchored where the user is typing (such as the recent-dictations menu, #225).
    static func readCaretAnchor(completion: @escaping (Focus?) -> Void) {
        followQueue.async {
            let read = readFocus(requestingAccessibility: false)
            DispatchQueue.main.async { completion(read) }
        }
    }

    private static func focused(requestingAccessibility: Bool) -> Focus {
        readFocus(requestingAccessibility: requestingAccessibility) ?? Focus()
    }

    /// As `focused()`, but nil when the focused element could not be read at all
    /// (an AX error or timeout), so a follow-up read keeps the last good focus.
    /// Apps are asked for their accessibility tree only when the pill tracks the
    /// caret: Bottom of screen and Off need no caret, and the browser switch slows
    /// window managers.
    private static func readFocus(requestingAccessibility: Bool = true, session: Int? = nil) -> Focus? {
        // Always on followQueue: at recording start (asynchronously with fallback) and by follow().
        // Apple: kAXBoundsForRangeParameterizedAttribute returns screen coordinates.
        let system = AXUIElementCreateSystemWide()
        // On the system-wide element this sets every AX call in v2t (Apple,
        // AXUIElementSetMessagingTimeout): a hung app holds followQueue for 1 s, not 6.
        AXUIElementSetMessagingTimeout(system, 1)
        guard let primary = NSScreen.screens.first else { return nil }
        let app = NSWorkspace.shared.frontmostApplication
        var focused: CFTypeRef?
        // The system-wide lookup can fail with kAXErrorCannotComplete where asking
        // the frontmost app directly works (measured from a child of Claude.app,
        // 2026-10-12), so the app is asked next.
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) != .success, let app {
            AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                          kAXFocusedUIElementAttribute as CFString, &focused)
        }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            if let app, requestingAccessibility { handleFocusAccessibility(app, caretMeasured: false, session: session) }
            return nil
        }
        let element = focused as! AXUIElement
        var result = Focus()
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        result.source = "\(app?.bundleIdentifier ?? "?") \(role as? String ?? "?")"
        // A focused button or option can carry a text range (Claude's question
        // panel, 2026-10-08) but is not where the text goes.
        if let role = role as? String, nonText.contains(role) {
            if let app, requestingAccessibility { handleFocusAccessibility(app, caretMeasured: false, nonText: true, session: session) }
            return result
        }
        let flip = { (rect: CGRect) in
            NSRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        var frame: CGRect?  // the element's, in accessibility (top-left) coordinates
        var position = CGPoint.zero, size = CGSize.zero
        var positionValue: CFTypeRef?, sizeValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
           let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID(),
           AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
           AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
           let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID(),
           AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
           size.width >= 120, size.height >= 20 {
            frame = CGRect(origin: position, size: size)
            result.box = flip(CGRect(origin: position, size: size))
        }
        // Only an editable element has a caret: a click in plain text (Claude's
        // transcript, 2026-10-12) leaves a selection there, which is not where
        // the text goes.
        var ancestor: CFTypeRef?
        let editable = (role as? String).map(textRoles.contains) == true
            || AXUIElementCopyAttributeValue(element, "AXEditableAncestor" as CFString, &ancestor) == .success
        result.editable = editable
        var selected: CFTypeRef?
        if editable, AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selected) == .success,
           let selected, CFGetTypeID(selected) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(selected as! AXValue, .cfRange, &range) {
                result.caret = caret(element, range, in: frame).map(flip)
                // Enter pressed in an empty field leaves only line breaks to measure.
                result.atStart = range.location == 0 || result.caret == nil && range.location <= 64
                    && string(element, CFRange(location: 0, length: range.location))?.allSatisfy(\.isNewline) == true
                result.source += result.caret == nil ? " no-caret" : " caret"
            }
        } else if let field = markerField(element) {
            // Firefox and Zen report the page itself as focused, with no text range,
            // and answer the caret of the field being typed in by text markers; the
            // marker must sit in an editable field.
            if let rect = markerCaret(element), frame.map({ $0.contains(CGPoint(x: rect.minX, y: rect.midY)) }) ?? true {
                result.caret = flip(rect)
                result.source += " marker"
            } else if let fieldFrame = Self.frame(field) {
                // No measurable caret: the field stands in for the page, with the
                // empty-field estimate when it holds no text.
                result.box = flip(fieldFrame)
                result.editable = true
                var count: CFTypeRef?
                result.atStart = AXUIElementCopyAttributeValue(field, kAXNumberOfCharactersAttribute as CFString, &count) == .success
                    && (count as? Int) == 0
                result.source += " marker-field"
            }
        } else {
            result.source += " no-text"
        }
        // Only ask an app to build its full accessibility tree when no caret was
        // measured (cold or partial-AX Electron/Chromium, Gecko marker-field).
        // Apps that already exposed a measurable caret (native apps, held Electron
        // apps, or apps where another assistive tool already enabled the tree)
        // skip the request without re-writing true or stealing ownership.
        if let app, requestingAccessibility {
            handleFocusAccessibility(app, caretMeasured: result.caret != nil, session: session)
        }
        return result
    }

    /// The caret at the start of `range`, in accessibility coordinates. Native
    /// text views and Chromium text areas answer for the empty range there.
    /// Chromium's rich text fields do not (measured 2026-10-07): Chrome, Brave and
    /// Claude's message box answer through text markers only, and some fields
    /// for whole characters only, so the character before the caret is measured.
    /// The caret sits at its right edge or, past line breaks, at the start of a
    /// line below it: a line break itself has no usable bounds.
    private static func caret(_ element: AXUIElement, _ range: CFRange, in frame: CGRect?) -> CGRect? {
        let location = range.location
        if let rect = bounds(element, CFRange(location: location, length: 0)) { return rect }
        // The marker is the document's selection, so it must sit in this field.
        if range.length == 0, let rect = markerCaret(element, measureBefore: location > 0),
           frame.map({ $0.insetBy(dx: -4, dy: -4).contains(CGPoint(x: rect.minX, y: rect.midY)) }) ?? true {
            return rect
        }
        guard location > 0 else { return nil }
        // Enough text to reach back past the line breaks to where the line of text
        // before them starts.
        let start = max(0, location - 512)
        let before = string(element, CFRange(location: start, length: location - start)) ?? ""
        let breaks = before.reversed().prefix(while: \.isNewline)
        guard !breaks.isEmpty else {
            guard let rect = bounds(element, CFRange(location: location - 1, length: 1)) else { return nil }
            return CGRect(x: rect.maxX, y: rect.minY, width: 1, height: rect.height)
        }
        let text = before.dropLast(breaks.count)
        guard let last = text.last else { return nil }  // only line breaks: the empty-field estimate
        let lastLength = last.utf16.count
        let lastStart = location - breaks.reduce(0) { $0 + $1.utf16.count } - lastLength
        guard let rect = bounds(element, CFRange(location: lastStart, length: lastLength)) else { return nil }
        // Where that line of text starts: its left edge, else the empty-field estimate's.
        let newline = text.lastIndex(where: \.isNewline)
        let lineStart = newline.map { start + text[...$0].utf16.count } ?? (start == 0 ? 0 : nil)
        let first = lineStart.flatMap { bounds(element, CFRange(location: $0, length: 1)) }
        let left = first?.minX ?? frame.map { $0.minX + 16 } ?? rect.minX
        // The line pitch, from the line above it when that has text: the glyph
        // height alone falls short of it (15 pt for 22 pt lines).
        var pitch = rect.height
        if let newline, let first, newline > text.startIndex,
           case let above = text[text.index(before: newline)], !above.isNewline,
           let prior = bounds(element, CFRange(location: start + text[..<newline].utf16.count - above.utf16.count,
                                               length: above.utf16.count)),
           first.minY > prior.minY {
            pitch = first.minY - prior.minY
        }
        return CGRect(x: left, y: rect.minY + pitch * CGFloat(breaks.count), width: 1, height: rect.height)
    }

    /// The screen rect of `range` in `element`, or nil when the app has none.
    private static func bounds(_ element: AXUIElement, _ range: CFRange) -> CGRect? {
        var range = range
        guard let selection = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, selection, &value) == .success
        else { return nil }
        return rect(value)
    }

    /// The caret by text markers (Chromium, WebKit): the empty range at it,
    /// else the character before it, or after a line break the line it starts.
    /// For a moment after accessibility is switched on, Chromium answers line
    /// or paragraph boxes and steps markers a whole box at a time; those are
    /// refused, and the next read finds the caret.
    private static func markerCaret(_ element: AXUIElement, measureBefore: Bool = true) -> CGRect? {
        var selected: CFTypeRef?, previous: CFTypeRef?, text: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &selected) == .success,
              let selected, CFGetTypeID(selected) == AXTextMarkerRangeGetTypeID()
        else { return nil }
        let caret = AXTextMarkerRangeCopyStartMarker(selected as! AXTextMarkerRange)
        let here = markerBounds(element, AXTextMarkerRangeCreate(nil, caret, caret))
        if let here, here.width < 1 { return here }
        // At the field's start the character before belongs to whatever precedes
        // the field (a label), so an empty field gets the start-of-field estimate.
        guard measureBefore else { return nil }
        guard AXUIElementCopyParameterizedAttributeValue(element, "AXPreviousTextMarkerForTextMarker" as CFString, caret, &previous) == .success,
              let previous, CFGetTypeID(previous) == AXTextMarkerGetTypeID()
        else { return nil }
        // The character before may sit outside the field, in a label (Claude's empty
        // box, 2026-10-08: the caret's marker named the field as its editable
        // ancestor, the one before it none): refused unless both name the same field.
        if let field = editableAncestor(element, of: caret),
           editableAncestor(element, of: previous as! AXTextMarker).map({ !CFEqual(field, $0) }) ?? true {
            return nil
        }
        let before = AXTextMarkerRangeCreate(nil, previous as! AXTextMarker, caret)
        guard AXUIElementCopyParameterizedAttributeValue(element, "AXStringForTextMarkerRange" as CFString, before, &text) == .success,
              let string = text as? String, string.count == 1, let character = string.first
        else { return nil }
        if character.isNewline { return here.map { CGRect(x: $0.minX, y: $0.minY, width: 1, height: $0.height) } }
        return markerBounds(element, before).map { CGRect(x: $0.maxX, y: $0.minY, width: 1, height: $0.height) }
    }

    /// The editable element holding the caret's text marker, or nil.
    private static func markerField(_ element: AXUIElement) -> AXUIElement? {
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &selected) == .success,
              let selected, CFGetTypeID(selected) == AXTextMarkerRangeGetTypeID()
        else { return nil }
        return editableAncestor(element, of: AXTextMarkerRangeCopyStartMarker(selected as! AXTextMarkerRange))
    }

    /// An element's frame in accessibility (top-left) coordinates, or nil.
    private static func frame(_ element: AXUIElement) -> CGRect? {
        var position = CGPoint.zero, size = CGSize.zero
        var positionValue: CFTypeRef?, sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID(),
              AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID(),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.height > 0
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// The editable element (text field, rich editor) holding `marker`, or nil
    /// when it is not in one or the app does not say.
    private static func editableAncestor(_ element: AXUIElement, of marker: AXTextMarker) -> AXUIElement? {
        var holder: CFTypeRef?, ancestor: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, "AXUIElementForTextMarker" as CFString, marker, &holder) == .success,
              let holder, CFGetTypeID(holder) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(holder as! AXUIElement, "AXEditableAncestor" as CFString, &ancestor) == .success,
              let ancestor, CFGetTypeID(ancestor) == AXUIElementGetTypeID()
        else { return nil }
        return (ancestor as! AXUIElement)
    }

    /// The screen rect of a text-marker range, or nil when the app has none.
    private static func markerBounds(_ element: AXUIElement, _ range: AXTextMarkerRange) -> CGRect? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, "AXBoundsForTextMarkerRange" as CFString, range, &value) == .success
        else { return nil }
        return rect(value)
    }

    /// A rect an accessibility query answered, or nil when it has no height.
    private static func rect(_ value: CFTypeRef?) -> CGRect? {
        var rect = CGRect.zero
        guard let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cgRect, &rect), rect.height > 0
        else { return nil }
        return rect
    }

    /// The text of `range` in `element`, or nil when the app has none.
    private static func string(_ element: AXUIElement, _ range: CFRange) -> String? {
        var range = range
        guard let selection = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, selection, &value) == .success
        else { return nil }
        return value as? String
    }

    private static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]
    private static let nonText: Set<String> = ["AXButton", "AXRadioButton", "AXCheckBox", "AXLink", "AXMenuItem", "AXPopUpButton"]

    /// Tracks accessibility switches turned on for this dictation so each is
    /// switched back off when it ends. Idle release writes execute on `releaseQueue`
    /// so a hung browser's timeout never stalls `followQueue`.
    private static let accessibility = PillAccessibility.live(on: releaseQueue)

    private static func handleFocusAccessibility(_ app: NSRunningApplication, caretMeasured: Bool, nonText: Bool = false, session: Int? = nil) {
        accessibility.handleFocus(
            pid: app.processIdentifier,
            caretMeasured: caretMeasured,
            nonText: nonText,
            kind: PillAccessibility.appKind(bundleURL: app.bundleURL),
            session: session)
    }

    /// Stop timers and clear visible/following state without starting a fade animation.
    private func stopTracking() {
        visible = false
        renewableAt = -.infinity
        initialFocusFallback?.invalidate()
        initialFocusFallback = nil
        awaitingInitialFocus = false
        ticker?.invalidate()
        ticker = nil
        follower?.invalidate()
        follower = nil
        followGeneration += 1
        following = false
    }

    /// On quit, mid-dictation or idle-hold included: flush owned switches synchronously
    /// (without waiting on any stuck `followQueue` read) and leave any timed-out targets
    /// persisted on disk for the next launch to restore (#48).
    func teardown() {
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
        stopTracking()
        dictating = false
        axSession = nil
        autoreleasepool {
            let old = panel
            old.orderOut(nil)
            old.contentView = nil
            old.close()
            panel = Self.makePanel()
        }
        accessibilityTracker.release(immediate: true, synchronous: true)
    }

    /// One line in the engine's log per show and move: where the bubble went and
    /// why, positions only, never text.
    private func log(_ event: String) {
        let at = { (rect: NSRect?) in rect.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "none" }
        onLog?("pill \(event): \(focus.source.isEmpty ? "no focus" : focus.source), caret \(at(focus.caret)), box \(at(focus.box)), "
            + "frame \(at(visible ? panel.frame : nil)), screen \(at(screen?.frame)), on active space \(isPanelOnActiveSpace(panel)), wid \(panel.windowNumber)")
    }

    private func hide() {
        guard visible else { return }
        stopTracking()
        let closing = panel
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; closing.animator().alphaValue = 0 }) { [weak self] in
            autoreleasepool {
                guard let self, !self.visible, self.panel === closing else { return }
                let ignoresMouse = closing.ignoresMouseEvents
                closing.orderOut(nil)
                closing.contentView = nil
                closing.close()
                let idle = Self.makePanel()
                idle.ignoresMouseEvents = ignoresMouse
                self.panel = idle
            }
        }
    }
}

/// Input levels scroll while recording; transcription travels across the bars;
/// cleanup pulses in place. Optional live words have no placeholder/status text.
final class PillView: NSView {
    /// The engine's start or stop: bars travelling while it works, then a mark.
    enum StatusIcon: Equatable { case spinner, check, stopped }
    var statusText = ""
    var statusIcon = StatusIcon.spinner
    var style = PillStyle.cursorBubble
    /// Injectable monotonic clock for deterministic native tests.
    var now: () -> TimeInterval = { CACurrentMediaTime() }
    /// Notifies `Pill` when the elapsed counter widens across a digit boundary (e.g. 9:59 -> 10:00).
    var onSizeChange: (() -> Void)?
    var phase = "idle" {
        didSet {
            if phase == "recording" && oldValue != "recording" {
                recordingSince = now()
                recordingSeconds = 0
            }
            if phase == "cleaning" && oldValue != "cleaning" {
                cleaningSince = now()
                cleaningTenths = 0
            }
        }
    }
    private var recordingSince: TimeInterval = 0
    /// Whole seconds elapsed since recording started, moved on only by begin()/tick() so
    /// the menu app's one-second refresh redraw cannot shift a second early.
    private(set) var recordingSeconds = 0
    private var cleaningSince = CACurrentMediaTime()
    /// The cleanup count in tenths of a second, moved on only by tick(). The menu app's
    /// one-second refresh redraws the pill between ticks, and a count read off the clock
    /// there jumped a tenth early: once a second one tenth showed for 50 ms and the next
    /// for 150 ms (2026-11-08).
    private var cleaningTenths = 0
    var partial = ""
    var notice = ""
    /// A double-tap recording, which the next tap of the key stops: said at the pill's right end.
    var handsFree = false
    var hotkeyName = "fn"
    /// What landed, for a moment after the paste ("Pasted · 41 words").
    var doneText = ""
    private var bars = [CGFloat](repeating: 0, count: 64)
    private var loudest: Double?  // since the last tick
    var tailBelow = true
    var tailX: CGFloat = 0  // the middle of the tail's base, from the bubble's left edge
    var hasTail: Bool { style == .cursorBubble && phase != "cancelled" && phase != "done" }
    /// The tail tip's distance from the bubble's left edge with the base's middle
    /// at its leftmost (tail + 9 pt in): the tip runs tail + 3 pt left of it.
    static let tipInset: CGFloat = 6
    static let timerFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    static let chipFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    /// The red recording dot's diameter: a shape as well as a colour.
    static let dot: CGFloat = 8
    /// The waveform's width when no words show.
    static let recordingBars: CGFloat = 72

    var showsRecordingTimer: Bool { phase == "recording" }
    var recordingTimerText: String { Self.formatElapsed(recordingSeconds) }

    /// Format elapsed seconds as `m:ss` (`0:00`, `0:14`, `1:05`, `12:34`), switching to
    /// `h:mm:ss` at one hour (`1:00:00`).
    static func formatElapsed(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private static func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The recording's time, inside the pill at its right end.
    var timerWidth: CGFloat { Self.width(recordingTimerText, Self.timerFont) }
    var handsFreeText: String { "\(hotkeyName) to stop" }
    /// The hands-free chip and the gap before it; none when holding the key.
    var handsFreeWidth: CGFloat { handsFree ? 8 + Self.width(handsFreeText, Self.chipFont) + 12 : 0 }
    static let transcribingText = "Transcribing"

    /// "Pasted · 41 words" when the engine's status moves into idle carrying its last paste (`delivered`), else nil.
    /// Any way into idle counts: a fast dictation's statuses coalesce into one read (recording, then idle), and a
    /// second read of the same file is idle to idle, which never says it twice.
    static func doneText(from before: String, to phase: String, status: [String: Any]) -> String? {
        guard phase == "idle", before != "idle", let delivered = status["delivered"] as? [String: Any],
              let words = delivered["words"] as? Int else { return nil }
        return "Pasted · \(words) word\(words == 1 ? "" : "s")"
    }
    func cleaningText(_ tenths: Int) -> String { String(format: "Cleaning up %.1f s", Double(tenths) / 10) }

    var pillBodyWidth: CGFloat {
        let lead = 14 + Self.dot + 8  // the dot, then the waveform
        let trail = 8 + timerWidth + handsFreeWidth + 14
        let textWidth = min(252, Self.width(partial, Self.font))
        let noticeWidth = min(320, Self.width(notice, Self.font))
        switch phase {
        case "recording" where !notice.isEmpty: return lead + 44 + 12 + noticeWidth + trail
        case "recording" where !partial.isEmpty: return lead + 44 + 12 + textWidth + trail
        case "recording": return lead + Self.recordingBars + trail
        case "status":
            return 14 + (statusIcon == .spinner ? 28 : 16) + 8 + Self.width(statusText, Self.font) + 16
        case "transcribing": return 14 + 28 + 8 + Self.width(Self.transcribingText, Self.font) + 16
        // as wide as its widest count under a minute, so the count never moves the pill
        case "cleaning": return 14 + 16 + 8 + Self.width(cleaningText(599), Self.font) + 16
        case "done": return 14 + 16 + 8 + Self.width(doneText, Self.font) + 16
        default: return 116
        }
    }

    var compactSize: NSSize {
        NSSize(width: pillBodyWidth, height: 34 + (hasTail ? Self.tail : 0))
    }

    func begin() {
        bars = [CGFloat](repeating: 0, count: bars.count)
        loudest = nil
        recordingSince = now()
        recordingSeconds = 0
    }

    func push(_ rms: Double) {
        loudest = max(loudest ?? 0, rms)
    }

    /// One animation frame. A tick with no new level (input blocks longer
    /// than a frame) lets the last bar fade rather than drop to nothing.
    func tick() {
        if phase == "recording" {
            let next = loudest.map(Self.height) ?? (bars.last ?? 0) * 0.8
            bars.removeFirst()
            bars.append(((bars.last ?? 0) + next) / 2)
            loudest = nil
            let previousWidth = timerWidth
            recordingSeconds = max(0, Int(now() - recordingSince))
            if timerWidth != previousWidth { onSizeChange?() }
        } else if phase == "cleaning" {
            cleaningTenths = Int((now() - cleaningSince) * 10)
        }
        needsDisplay = true
    }

    /// RMS (full scale 1) to bar height on a decibel scale: -50 dBFS, a quiet
    /// room, is a dot; -20 dBFS, loud close speech, fills the bar.
    static func height(_ rms: Double) -> CGFloat {
        CGFloat(min(max((20 * log10(max(rms, 1e-6)) + 50) / 30, 0), 1))
    }

    override func draw(_ dirtyRect: NSRect) {
        var body = bounds
        let bubble = hasTail
        if bubble {
            body.size.height -= Self.tail
            if tailBelow { body.origin.y += Self.tail }
        }
        let radius = body.height / 2
        let capsule = NSBezierPath(roundedRect: body.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let tail = NSBezierPath()
        if bubble {
            // A Messages-style curl at 45 degrees: a base inside the bubble, a convex
            // sweep out to a tip down-left of it (up-left below the caret), and a
            // concave curl back.
            let t = Self.tail, edge = tailBelow ? bounds.minY : bounds.maxY
            let s: CGFloat = tailBelow ? 1 : -1  // from the tip's edge into the bubble
            let base = tailBelow ? body.minY + 3 : body.maxY - 3
            let tip = NSPoint(x: tailX - (t + 3), y: edge)
            tail.move(to: NSPoint(x: tailX + 7, y: base))
            tail.curve(to: tip, controlPoint1: NSPoint(x: tailX + 5, y: edge + s * 0.4 * t),
                       controlPoint2: NSPoint(x: tailX - 0.4 * t, y: edge))
            tail.curve(to: NSPoint(x: tailX - 5, y: base), controlPoint1: NSPoint(x: tailX - 0.3 * t, y: edge + s * 0.45 * t),
                       controlPoint2: NSPoint(x: tailX - 4, y: base - s * 5))
            tail.close()
        }
        // Bubble and tail in one translucent layer, so their overlap is not darker.
        if let context = NSGraphicsContext.current?.cgContext {
            context.saveGState()
            context.setAlpha(0.92)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            NSColor(white: 0.07, alpha: 1).setFill()
            capsule.fill()
            tail.fill()
            context.endTransparencyLayer()
            context.restoreGState()
        }
        // The outline stops where the tail joins.
        NSGraphicsContext.saveGraphicsState()
        if bubble {
            let clip = NSBezierPath(rect: bounds)
            clip.appendRect(NSRect(x: tailX - 5, y: tailBelow ? body.minY - 1 : body.maxY - 3, width: 12, height: 4))
            clip.windingRule = .evenOdd
            clip.addClip()
        }
        NSColor(white: 1, alpha: 0.14).setStroke()
        capsule.stroke()
        NSGraphicsContext.restoreGraphicsState()
        if phase == "status" {
            let mark: CGFloat = statusIcon == .spinner ? 28 : 16
            if statusIcon == .spinner {
                drawBars(in: NSRect(x: 14, y: body.minY + 10, width: mark, height: body.height - 20))
            } else if let image = NSImage(systemSymbolName: statusIcon == .check ? "checkmark" : "stop.fill",
                                          accessibilityDescription: statusText)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold)) {
                let tinted = NSImage(size: image.size, flipped: false) { rect in
                    image.draw(in: rect)
                    NSColor(white: 1, alpha: 0.9).set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: NSRect(x: 14 + (mark - image.size.width) / 2, y: body.midY - image.size.height / 2,
                                       width: image.size.width, height: image.size.height))
            }
            drawText(statusText, in: NSRect(x: 14 + mark + 8, y: body.minY, width: body.width - mark - 36, height: body.height),
                     color: NSColor(white: 1, alpha: 0.9))
            return
        }
        if phase == "cancelled" {
            drawText("Cancelled", in: NSRect(x: 16, y: 0, width: bounds.width - 112, height: bounds.height),
                     color: NSColor(white: 1, alpha: 0.9))
            return
        }
        if phase == "done" {
            drawSymbol("checkmark", at: NSPoint(x: 14 + 8, y: body.midY))
            drawText(doneText, in: NSRect(x: 14 + 16 + 8, y: body.minY, width: body.width - 54, height: body.height),
                     color: NSColor(white: 1, alpha: 0.92))
            return
        }
        if phase == "recording" {
            // a red dot (a shape, not the colour alone), the waveform or the words, the time, and when
            // hands-free, which key stops it
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: 14, y: body.midY - Self.dot / 2, width: Self.dot, height: Self.dot)).fill()
            let start = 14 + Self.dot + 8
            let right = body.maxX - 14
            if handsFree {
                let chipWidth = handsFreeWidth - 8
                let chip = NSRect(x: right - chipWidth, y: body.midY - 9, width: chipWidth, height: 18)
                NSColor(white: 1, alpha: 0.16).setFill()
                NSBezierPath(roundedRect: chip, xRadius: 9, yRadius: 9).fill()
                drawText(handsFreeText, in: chip, color: NSColor(white: 1, alpha: 0.92), font: Self.chipFont, alignment: .center)
            }
            let timerX = right - handsFreeWidth - timerWidth
            drawText(recordingTimerText, in: NSRect(x: timerX, y: body.minY, width: timerWidth, height: body.height),
                     color: NSColor(white: 1, alpha: 0.7), font: Self.timerFont, alignment: .right)
            let end = timerX - 8
            if !notice.isEmpty || !partial.isEmpty {
                drawBars(in: NSRect(x: start, y: body.minY + 10, width: 44, height: body.height - 20))
                let words = NSRect(x: start + 44 + 12, y: body.minY, width: max(0, end - start - 56), height: body.height)
                if !notice.isEmpty {
                    drawText(notice, in: words, color: NSColor(white: 1, alpha: 0.92))
                } else {
                    drawWords(in: words)
                }
            } else {
                drawBars(in: NSRect(x: start, y: body.minY + 9, width: max(0, end - start), height: body.height - 18))
            }
        } else if phase == "transcribing" {
            drawBars(in: NSRect(x: 14, y: body.minY + 10, width: 28, height: body.height - 20))
            drawText(Self.transcribingText, in: NSRect(x: 14 + 28 + 8, y: body.minY, width: body.width - 66, height: body.height),
                     color: NSColor(white: 1, alpha: 0.9))
        } else if phase == "cleaning" {
            // Count the cleanup up live, so its speed is visible every time.
            drawSymbol("sparkles", at: NSPoint(x: 14 + 8, y: body.midY))
            drawText(cleaningText(cleaningTenths), in: NSRect(x: 14 + 16 + 8, y: body.minY, width: body.width - 54, height: body.height),
                     color: NSColor(white: 1, alpha: 0.9))
        } else {
            drawBars(in: body.insetBy(dx: 16, dy: 9))
        }
    }

    /// A white SF Symbol centred on `center`, as the status marks are.
    private func drawSymbol(_ name: String, at center: NSPoint) {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold)) else { return }
        let tinted = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            NSColor(white: 1, alpha: 0.9).set()
            rect.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: NSRect(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2,
                               width: image.size.width, height: image.size.height))
    }

    /// Drop the oldest whole words when live text overflows the compact width.
    private func drawWords(in rect: NSRect) {
        var words = partial.split(whereSeparator: \.isWhitespace)
        var shown = words.joined(separator: " ")
        while words.count > 1 && (shown as NSString).size(withAttributes: [.font: Self.font]).width > rect.width {
            words.removeFirst()
            shown = "…" + words.joined(separator: " ")
        }
        drawText(shown, in: rect, color: NSColor(white: 1, alpha: 0.92), truncation: .byTruncatingHead)
    }

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    static let tail: CGFloat = 9

    private func drawBars(in rect: NSRect) {
        let width: CGFloat = 3, gap: CGFloat = 2.5
        let count = min(bars.count, max(1, Int((rect.width + gap) / (width + gap))))
        let values: [CGFloat]
        if phase == "recording" {
            values = Array(bars.suffix(count))
            NSColor.white.setFill()
        } else {  // transcription travels; cleanup breathes in place
            let t = CACurrentMediaTime()
            values = (0..<count).map { (index: Int) -> CGFloat in
                let offset = phase == "cleaning" ? 0 : Double(index) * 0.55
                let wave: Double = (1 + sin(t * 3 + offset)) / 2
                return CGFloat(0.15 + 0.5 * wave)
            }
            NSColor(white: 1, alpha: 0.55).setFill()
        }
        var x = rect.minX + (rect.width - (CGFloat(count) * (width + gap) - gap)) / 2
        for value in values {
            let height = max(width, value * rect.height)
            NSBezierPath(roundedRect: NSRect(x: x, y: rect.midY - height / 2, width: width, height: height),
                         xRadius: width / 2, yRadius: width / 2).fill()
            x += width + gap
        }
    }

    private func drawText(_ text: String, in rect: NSRect, color: NSColor, truncation: NSLineBreakMode = .byTruncatingTail,
                          font: NSFont = PillView.font, alignment: NSTextAlignment = .left) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = truncation
        paragraph.alignment = alignment
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        let line = ceil(font.ascender - font.descender)
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        NSAttributedString(string: flat, attributes: attributes)
            .draw(in: NSRect(x: rect.minX, y: rect.midY - line / 2, width: rect.width, height: line))
    }
}
