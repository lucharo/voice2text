import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import SQLite3

/// One recent dictation read read-only from `history/history.sqlite` (#225).
struct RecentDictation: Equatable {
    let id: Int64
    let date: Date?
    let text: String
}

/// Read-only access to `~/.v2t/history/history.sqlite` and timestamp/text formatting
/// matching the iPhone keyboard's Recent dictations panel (#278, #225).
enum RecentDictationsStore {
    static let defaultLimit = 10

    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Loads up to `limit` newest non-empty dictations from `historyURL` without
    /// creating or mutating the SQLite file.
    static func load(historyURL: URL, limit: Int = defaultLimit) -> [RecentDictation] {
        guard limit > 0, FileManager.default.fileExists(atPath: historyURL.path) else { return [] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(historyURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        let query = """
            SELECT id, ts, COALESCE(clean, ''), COALESCE(raw, '')
            FROM transcriptions
            WHERE COALESCE(clean, '') != '' OR COALESCE(raw, '') != ''
            ORDER BY id DESC
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var entries: [RecentDictation] = []
        while entries.count < limit, sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let ts = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let clean = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let raw = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let text = clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? raw : clean
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            entries.append(RecentDictation(id: id, date: parseTimestamp(ts), text: text))
        }
        return entries
    }

    static func parseTimestamp(_ text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        return isoFractional.date(from: text)
            ?? isoPlain.date(from: text)
            ?? isoFractional.date(from: text + "Z")
            ?? isoPlain.date(from: text + "Z")
    }

    /// Relative timestamp matching iOS `HistoryPanel.when(_:now:calendar:)` (#278):
    /// "now", "4 min", "14:05" today, "Yesterday", "Mon" this week, "12 Nov" before.
    static func formatWhen(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 { return "now" }
        if elapsed < 3600 { return "\(Int(elapsed / 60)) min" }
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        if elapsed < 6 * 86400 {
            return date.formatted(.dateTime.weekday(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// Single-space collapsed preview text so multi-line dictations wrap cleanly in two lines.
    static func preview(_ text: String, limit: Int = 180) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Pure screen placement for the recent-dictations menu, reusing `Pill.Focus`'s caret
/// and editable-field geometry (#225).
enum RecentDictationsAnchor {
    static let margin: CGFloat = 8
    static let caretGap: CGFloat = 8

    static func origin(
        for size: NSSize,
        focus: Pill.Focus?,
        mouse: NSPoint,
        screens: [NSRect],
        fallbackScreen: NSRect
    ) -> NSPoint {
        let probe = (focus?.caret ?? focus?.box).map { NSPoint(x: $0.midX, y: $0.midY) } ?? mouse
        let screen = screens.first(where: { NSMouseInRect(probe, $0, false) })
            ?? screens.first(where: { NSMouseInRect(mouse, $0, false) })
            ?? fallbackScreen

        // Reuse Pill.place()'s target rules: real caret, else estimated caret in a
        // compact editable field; otherwise anchor at the mouse pointer.
        let target: NSRect?
        if let caret = focus?.caret {
            target = caret
        } else if let box = focus?.box,
                  focus?.editable == true,
                  box.height <= screen.height * 0.4 {
            let x = (focus?.atStart ?? false) ? box.minX + 16 : box.midX
            target = NSRect(x: x, y: box.midY - 9, width: 1, height: 18)
        } else {
            target = nil
        }

        let minX = screen.minX + margin
        let maxX = max(minX, screen.maxX - size.width - margin)
        let minY = screen.minY + margin
        let maxY = max(minY, screen.maxY - size.height - margin)

        var x: CGFloat
        var y: CGFloat
        if let target {
            x = target.minX - 12
            // Prefer opening just below the caret so the line being typed stays visible.
            let below = target.minY - caretGap - size.height
            let above = target.maxY + caretGap
            if below >= minY {
                y = below
            } else if above + size.height <= screen.maxY - margin {
                y = above
            } else {
                y = below
            }
        } else {
            x = mouse.x - 16
            let below = mouse.y - size.height - 12
            let above = mouse.y + 12
            y = below >= minY ? below : (above + size.height <= screen.maxY - margin ? above : below)
        }

        return NSPoint(x: min(max(x, minX), maxX), y: min(max(y, minY), maxY))
    }
}

/// Abstract pasteboard interface so tests exercise full save/paste/restore behaviour
/// without touching the user's real `NSPasteboard.general`.
protocol RecentPasteboardClient: AnyObject {
    var changeCount: Int { get }
    func snapshotItems() -> [[(NSPasteboard.PasteboardType, Data)]]
    /// Puts up text to paste, not to keep.
    @discardableResult func passThrough(_ string: String) -> Bool
    func clearContents()
    @discardableResult func setString(_ string: String) -> Bool
    func restoreItems(_ items: [[(NSPasteboard.PasteboardType, Data)]])
}

final class LivePasteboardClient: RecentPasteboardClient {
    // what clipboard managers go by (nspasteboard.org): text they do not keep, and a password
    static let passingThrough = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    func snapshotItems() -> [[(NSPasteboard.PasteboardType, Data)]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            }
        }
    }

    @discardableResult
    func passThrough(_ string: String) -> Bool {
        pasteboard.prepareForNewContents(with: .currentHostOnly)  // not on the user's other devices either
        pasteboard.setString("", forType: Self.passingThrough)  // first: a manager may look at any moment
        return pasteboard.setString(string, forType: .string)
    }

    func clearContents() {
        pasteboard.clearContents()
    }

    @discardableResult
    func setString(_ string: String) -> Bool {
        pasteboard.setString(string, forType: .string)
    }

    func restoreItems(_ items: [[(NSPasteboard.PasteboardType, Data)]]) {
        // a password goes back as its app put it there: on this Mac only
        let isPassword = items.joined().contains { $0.0 == Self.concealed }
        pasteboard.prepareForNewContents(with: isPassword ? .currentHostOnly : [])
        guard !items.isEmpty else { return }
        let objects: [NSPasteboardItem] = items.map { pairs in
            let item = NSPasteboardItem()
            for (type, data) in pairs { item.setData(data, forType: type) }
            return item
        }
        pasteboard.writeObjects(objects)
    }
}

/// Pastes a chosen dictation at the cursor while preserving the user's clipboard
/// (matching `v2t/app.py`'s `CLIPBOARD_RESTORE_S = 2.0`), or copies it directly (#225).
/// Coordinates bidirectionally with the Python engine via an exclusive `flock(2)` lease
/// on `V2T_HOME/run/clipboard.lock` held from snapshot through clipboard restore.
final class RecentDictationsPaster {
    static let clipboardRestoreDelay: TimeInterval = 2.0
    static let lockPollInterval: TimeInterval = 0.05
    static let lockWaitTimeout: TimeInterval = 3.0

    private let pasteboard: RecentPasteboardClient
    private let canPostPaste: () -> Bool
    private let postCommandV: () -> Void
    private let scheduleTimer: (TimeInterval, @escaping () -> Void) -> (() -> Void)
    private let now: () -> TimeInterval
    private let clipboardLockURL: () -> URL?
    private let currentFrontmostPID: () -> pid_t?
    private let lock = NSLock()
    private var pending: (id: UInt64, cancel: () -> Void, releaseLock: () -> Void, restore: () -> Void)?
    private var pendingDeferredPaste: (id: UInt64, cancel: () -> Void)?
    private var nextID: UInt64 = 0

    init(
        pasteboard: RecentPasteboardClient = LivePasteboardClient(),
        canPostPaste: @escaping () -> Bool = { AXIsProcessTrusted() },
        postCommandV: @escaping () -> Void = RecentDictationsPaster.livePostCommandV,
        scheduleRestore: @escaping (TimeInterval, @escaping () -> Void) -> (() -> Void) = RecentDictationsPaster.liveScheduleRestore,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        clipboardLockURL: @escaping () -> URL? = { nil },
        currentFrontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    ) {
        self.pasteboard = pasteboard
        self.canPostPaste = canPostPaste
        self.postCommandV = postCommandV
        self.scheduleTimer = scheduleRestore
        self.now = now
        self.clipboardLockURL = clipboardLockURL
        self.currentFrontmostPID = currentFrontmostPID
    }

    deinit {
        lock.lock()
        let oldPending = pending
        pending = nil
        let oldDeferred = pendingDeferredPaste
        pendingDeferredPaste = nil
        lock.unlock()
        oldDeferred?.cancel()
        oldPending?.cancel()
        oldPending?.releaseLock()
    }

    static func livePostCommandV() {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    static func liveScheduleRestore(_ delay: TimeInterval, _ work: @escaping () -> Void) -> (() -> Void) {
        let item = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }

    /// Copies `text` to the clipboard (cancelling any prior paste's restore, releasing
    /// any held `clipboard.lock` lease, and cancelling any deferred lock wait).
    func copy(_ text: String) {
        lock.lock()
        let old = pending
        pending = nil
        let oldDeferred = pendingDeferredPaste
        pendingDeferredPaste = nil
        lock.unlock()
        oldDeferred?.cancel()
        old?.cancel()
        old?.releaseLock()
        pasteboard.clearContents()
        _ = pasteboard.setString(text)
    }

    /// Pastes `text` via Cmd+V and restores the pre-paste clipboard after 2 s unless
    /// something else wrote the clipboard in the meantime. Acquires an exclusive
    /// `flock(2)` on `run/clipboard.lock` (shared with `v2t/app.py`) before snapshotting
    /// and holds it through restore so engine and recent-dictation pastes serialize
    /// cleanly in both directions without clobbering the user's original clipboard.
    /// When `expectedPID` is supplied, cancels without modifying the clipboard or
    /// posting Cmd+V if focus moved to another application before delivery.
    /// If Accessibility is not granted, falls back to copying `text`.
    func paste(_ text: String, expectedPID: pid_t? = nil) {
        guard canPostPaste() else {
            copy(text)
            return
        }
        cancelDeferredPaste()
        guard destinationMatches(expectedPID) else { return }

        // Restore any earlier native paste first (releasing its clipboard.lock lease) so
        // back-to-back native pastes never block on our own lock and keep the original clipboard.
        flushPendingRestore()

        if let lockFD = tryAcquireClipboardLock() {
            pasteNow(text, expectedPID: expectedPID, lockFD: lockFD)
        } else {
            scheduleLockPoll(text: text, deadline: now() + Self.lockWaitTimeout, expectedPID: expectedPID)
        }
    }

    /// Attempts a non-blocking exclusive `flock(2)` on `clipboardLockURL`.
    /// Returns: `fd >= 0` when acquired, `-1` when no lock file is configured or open fails,
    /// or `nil` when another process (e.g. the Python engine) currently holds the lease.
    private func tryAcquireClipboardLock() -> Int32? {
        guard let url = clipboardLockURL() else { return -1 }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return -1 }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            return fd
        }
        let err = errno
        close(fd)
        if err == EWOULDBLOCK || err == EAGAIN {
            return nil
        }
        return -1
    }

    private func destinationMatches(_ expectedPID: pid_t?) -> Bool {
        guard let expectedPID else { return true }
        guard let frontmost = currentFrontmostPID() else { return false }
        return frontmost == expectedPID
    }

    private func scheduleLockPoll(text: String, deadline: TimeInterval, expectedPID: pid_t?) {
        guard destinationMatches(expectedPID) else { return }
        if let lockFD = tryAcquireClipboardLock() {
            pasteNow(text, expectedPID: expectedPID, lockFD: lockFD)
            return
        }
        let remaining = deadline - now()
        guard remaining > 0 else { return }
        let delay = min(Self.lockPollInterval, remaining)
        lock.lock()
        nextID += 1
        let deferredID = nextID
        let cancel = scheduleTimer(delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.pendingDeferredPaste?.id == deferredID else {
                self.lock.unlock()
                return
            }
            self.pendingDeferredPaste = nil
            self.lock.unlock()
            self.scheduleLockPoll(text: text, deadline: deadline, expectedPID: expectedPID)
        }
        pendingDeferredPaste = (id: deferredID, cancel: cancel)
        lock.unlock()
    }

    private func cancelDeferredPaste() {
        lock.lock()
        let old = pendingDeferredPaste
        pendingDeferredPaste = nil
        lock.unlock()
        old?.cancel()
    }

    private func pasteNow(_ text: String, expectedPID: pid_t?, lockFD: Int32) {
        var openFD = lockFD
        let fdLock = NSLock()
        let releaseLock: () -> Void = {
            fdLock.lock()
            let fd = openFD
            openFD = -1
            fdLock.unlock()
            if fd >= 0 { close(fd) }
        }

        guard destinationMatches(expectedPID) else {
            releaseLock()
            return
        }

        var saved: [[(NSPasteboard.PasteboardType, Data)]]?
        for _ in 0..<2 {
            let before = pasteboard.changeCount
            let snap = pasteboard.snapshotItems()
            if pasteboard.changeCount == before {
                saved = snap
                break
            }
        }
        guard let saved else {
            releaseLock()
            return
        }

        guard pasteboard.passThrough(text) else {
            pasteboard.restoreItems(saved)
            releaseLock()
            return
        }
        let pastedChange = pasteboard.changeCount
        postCommandV()

        let restoreClosure: () -> Void = { [weak self] in
            defer { releaseLock() }
            guard let self else { return }
            guard self.pasteboard.changeCount == pastedChange else { return }
            self.pasteboard.restoreItems(saved)
        }

        lock.lock()
        nextID += 1
        let pendingID = nextID
        let cancel = scheduleTimer(Self.clipboardRestoreDelay) { [weak self] in
            self?.runPendingRestore(onlyID: pendingID)
        }
        pending = (id: pendingID, cancel: cancel, releaseLock: releaseLock, restore: restoreClosure)
        lock.unlock()
    }

    /// Immediately executes and clears any pending clipboard restore (used on app quit
    /// or before a second paste).
    func flushPendingRestore() {
        cancelDeferredPaste()
        runPendingRestore(onlyID: nil)
    }

    private func runPendingRestore(onlyID: UInt64?) {
        lock.lock()
        guard let current = pending, onlyID == nil || current.id == onlyID else {
            lock.unlock()
            return
        }
        pending = nil
        lock.unlock()
        current.cancel()
        current.restore()
    }
}

/// Carbon global hotkey registration (default `⌃⌥V`) that requires no Accessibility grant
/// and swallows the trigger shortcut so it never leaks into the focused app (#225).
final class GlobalHotKey {
    struct Shortcut: Equatable {
        let keyCode: UInt32
        let carbonModifiers: UInt32
        let display: String

        static let defaultRecent = Shortcut(
            keyCode: UInt32(kVK_ANSI_V),
            carbonModifiers: UInt32(controlKey | optionKey),
            display: "⌃⌥V"
        )
    }

    private static let signature: OSType = 0x56325448  // "V2TH"
    private static var nextID: UInt32 = 1
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var eventHandlerRef: EventHandlerRef?

    private let id: UInt32
    private var hotKeyRef: EventHotKeyRef?

    init?(shortcut: Shortcut, onPress: @escaping () -> Void) {
        Self.installDispatcherIfNeeded()
        let id = Self.nextID
        Self.nextID += 1
        self.id = id
        Self.handlers[id] = onPress

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else {
            Self.handlers.removeValue(forKey: id)
            return nil
        }
        self.hotKeyRef = ref
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        Self.handlers.removeValue(forKey: id)
    }

    deinit {
        unregister()
    }

    private static func installDispatcherIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard err == noErr, hotKeyID.signature == GlobalHotKey.signature else {
                return OSStatus(eventNotHandledErr)
            }
            if let handler = GlobalHotKey.handlers[hotKeyID.id] {
                DispatchQueue.main.async(execute: handler)
                return noErr
            }
            return OSStatus(eventNotHandledErr)
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, nil, &eventHandlerRef)
    }
}

/// One row in `RecentDictationsView`: number shortcut (1-9), wrapped dictation preview,
/// relative timestamp, and an explicit action cue (shape + text, never colour alone).
final class RecentDictationsRowView: NSView {
    let index: Int
    let entry: RecentDictation
    var onHover: ((Int) -> Void)?
    var onPick: ((Int, Bool) -> Void)?  // (index, copyOnly)

    private let accentBar = NSView()
    private let badgeLabel: NSTextField
    private let textLabel: NSTextField
    private let whenLabel: NSTextField
    private let actionChip: NSTextField
    private var selectedState = false
    private var optionHeldState = false

    init(index: Int, entry: RecentDictation, whenText: String, width: CGFloat) {
        self.index = index
        self.entry = entry

        badgeLabel = NSTextField(labelWithString: index < 9 ? "\(index + 1)" : "")
        badgeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        badgeLabel.textColor = .secondaryLabelColor
        badgeLabel.alignment = .center
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        let previewText = RecentDictationsStore.preview(entry.text)
        textLabel = NSTextField(wrappingLabelWithString: previewText)
        textLabel.font = .systemFont(ofSize: 13)
        textLabel.textColor = .labelColor
        textLabel.usesSingleLineMode = false
        textLabel.maximumNumberOfLines = 2
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.cell?.truncatesLastVisibleLine = true
        textLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        textLabel.translatesAutoresizingMaskIntoConstraints = false

        whenLabel = NSTextField(labelWithString: whenText)
        whenLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        whenLabel.textColor = .secondaryLabelColor
        whenLabel.alignment = .right
        whenLabel.setContentHuggingPriority(.required, for: .horizontal)
        whenLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        whenLabel.translatesAutoresizingMaskIntoConstraints = false

        actionChip = NSTextField(labelWithString: "Paste ↩")
        actionChip.font = .systemFont(ofSize: 10.5, weight: .semibold)
        actionChip.textColor = .labelColor
        actionChip.alignment = .center
        actionChip.wantsLayer = true
        actionChip.layer?.cornerRadius = 5
        actionChip.isHidden = true
        actionChip.translatesAutoresizingMaskIntoConstraints = false

        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 50))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 0
        toolTip = entry.text

        accentBar.wantsLayer = true
        accentBar.layer?.cornerRadius = 1.5
        accentBar.isHidden = true
        accentBar.translatesAutoresizingMaskIntoConstraints = false

        addSubview(accentBar)
        addSubview(badgeLabel)
        addSubview(textLabel)
        addSubview(whenLabel)
        addSubview(actionChip)

        let textMaxWidth = max(140, width - 30 - 76 - 18)
        textLabel.preferredMaxLayoutWidth = textMaxWidth

        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            accentBar.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            accentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            accentBar.widthAnchor.constraint(equalToConstant: 3),

            badgeLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            badgeLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            badgeLabel.widthAnchor.constraint(equalToConstant: 14),

            textLabel.leadingAnchor.constraint(equalTo: badgeLabel.trailingAnchor, constant: 6),
            textLabel.trailingAnchor.constraint(equalTo: actionChip.leadingAnchor, constant: -8),
            textLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            textLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8),

            whenLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            whenLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            whenLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 66),

            actionChip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            actionChip.topAnchor.constraint(equalTo: whenLabel.bottomAnchor, constant: 4),
            actionChip.widthAnchor.constraint(equalToConstant: 66),
            actionChip.heightAnchor.constraint(equalToConstant: 18),
        ])

        let fittedTextHeight = min(36, ceil(textLabel.sizeThatFits(NSSize(width: textMaxWidth, height: 36)).height))
        let rowHeight = max(50, fittedTextHeight + 16)
        frame = NSRect(x: 0, y: 0, width: width, height: rowHeight)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(whenText.isEmpty ? entry.text : "\(entry.text), \(whenText)")
        setAccessibilityHelp("Pastes this dictation at the cursor. Hold Option to copy it.")
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        onPick?(index, optionHeldState || NSEvent.modifierFlags.contains(.option))
        return true
    }

    func setSelected(_ selected: Bool, optionHeld: Bool) {
        selectedState = selected
        optionHeldState = optionHeld
        accentBar.isHidden = !selected
        actionChip.isHidden = !selected
        actionChip.stringValue = optionHeld ? "Copy ⌥↩" : "Paste ↩"
        badgeLabel.textColor = selected ? .labelColor : .secondaryLabelColor
        updateColors()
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

    override func mouseEntered(with event: NSEvent) {
        onHover?(index)
    }

    override func mouseDown(with event: NSEvent) {
        onHover?(index)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onPick?(index, optionHeldState || event.modifierFlags.contains(.option))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if selectedState {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
                accentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                actionChip.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }
}

/// Content view of the floating Recent dictations menu (#225), matching the iPhone
/// keyboard's wording ("Recent dictations", "No dictations yet", relative dates).
final class RecentDictationsView: NSView {
    static let defaultWidth: CGFloat = 388
    static let maxListHeight: CGFloat = 410

    private let backdrop: NSVisualEffectView
    private let headerSeparator = NSView()
    private let footerSeparator = NSView()
    private let headerIcon = NSImageView()
    private let headerTitle = NSTextField(labelWithString: "Recent dictations")
    private let shortcutBadge: NSTextField
    private let closeButton: NSButton
    private let scrollView = NSScrollView()
    private let listContainer = FlippedView()
    private let emptyTitle = NSTextField(labelWithString: "No dictations yet")
    private let emptyHint = NSTextField(wrappingLabelWithString: "Dictate something and your recent transcriptions will appear here.")
    private let footerHint = NSTextField(labelWithString: "")

    private(set) var entries: [RecentDictation] = []
    private(set) var rowViews: [RecentDictationsRowView] = []
    private(set) var selectedIndex: Int = 0
    private(set) var optionHeld: Bool = false

    var onPick: ((RecentDictation, Bool) -> Void)?
    var onClose: (() -> Void)?

    init(entries: [RecentDictation], shortcutDisplay: String = GlobalHotKey.Shortcut.defaultRecent.display, now: Date = Date(), width: CGFloat = RecentDictationsView.defaultWidth) {
        backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 12
        backdrop.layer?.masksToBounds = true
        backdrop.layer?.borderWidth = 1

        shortcutBadge = NSTextField(labelWithString: shortcutDisplay)
        shortcutBadge.font = .monospacedSystemFont(ofSize: 10.5, weight: .medium)
        shortcutBadge.textColor = .secondaryLabelColor
        shortcutBadge.alignment = .center
        shortcutBadge.wantsLayer = true
        shortcutBadge.layer?.cornerRadius = 4

        closeButton = NSButton(frame: .zero)
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close recent dictations")
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.setAccessibilityLabel("Close recent dictations")
        closeButton.refusesFirstResponder = true

        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 180))
        wantsLayer = true
        layer?.cornerRadius = 12

        closeButton.target = self
        closeButton.action = #selector(closePressed)

        headerIcon.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
        headerIcon.contentTintColor = .secondaryLabelColor

        headerTitle.font = .systemFont(ofSize: 12.5, weight: .semibold)
        headerTitle.textColor = .secondaryLabelColor

        headerSeparator.wantsLayer = true
        footerSeparator.wantsLayer = true

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.documentView = listContainer

        emptyTitle.font = .systemFont(ofSize: 13.5, weight: .medium)
        emptyTitle.textColor = .secondaryLabelColor
        emptyTitle.alignment = .center

        emptyHint.font = .systemFont(ofSize: 11.5)
        emptyHint.textColor = .tertiaryLabelColor
        emptyHint.alignment = .center

        footerHint.font = .systemFont(ofSize: 11)
        footerHint.textColor = .secondaryLabelColor

        addSubview(backdrop)
        for subview in [headerIcon, headerTitle, shortcutBadge, closeButton, headerSeparator,
                        scrollView, emptyTitle, emptyHint, footerSeparator, footerHint] as [NSView] {
            backdrop.addSubview(subview)
        }

        configure(entries: entries, now: now)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    func configure(entries: [RecentDictation], now: Date = Date()) {
        self.entries = entries
        rowViews.forEach { $0.removeFromSuperview() }
        rowViews = []
        selectedIndex = 0

        let width = frame.width
        let headerH: CGFloat = 34
        let footerH: CGFloat = 28
        let rowPadX: CGFloat = 6
        let rowGap: CGFloat = 2
        let innerWidth = width - rowPadX * 2

        var totalRowsH: CGFloat = 0
        if entries.isEmpty {
            scrollView.isHidden = true
            emptyTitle.isHidden = false
            emptyHint.isHidden = false
            totalRowsH = 76
        } else {
            scrollView.isHidden = false
            emptyTitle.isHidden = true
            emptyHint.isHidden = true
            var y: CGFloat = 6
            for (idx, entry) in entries.enumerated() {
                let whenText = entry.date.map { RecentDictationsStore.formatWhen($0, now: now) } ?? ""
                let row = RecentDictationsRowView(index: idx, entry: entry, whenText: whenText, width: innerWidth)
                row.frame.origin = NSPoint(x: rowPadX, y: y)
                row.onHover = { [weak self] i in self?.select(index: i) }
                row.onPick = { [weak self] i, copyOnly in self?.pick(index: i, copyOnly: copyOnly) }
                listContainer.addSubview(row)
                rowViews.append(row)
                y += row.frame.height + rowGap
            }
            let contentHeight = y + 4
            listContainer.frame = NSRect(x: 0, y: 0, width: width, height: contentHeight)
            totalRowsH = min(Self.maxListHeight, contentHeight)
        }

        let totalHeight = headerH + 1 + totalRowsH + 1 + footerH
        frame = NSRect(origin: frame.origin, size: NSSize(width: width, height: totalHeight))
        backdrop.frame = bounds

        // AppKit coordinates (y=0 at bottom): footer at bottom, list in middle, header at top.
        footerHint.frame = NSRect(x: 12, y: 6, width: width - 24, height: 16)
        footerSeparator.frame = NSRect(x: 0, y: footerH, width: width, height: 1)

        let listBottom = footerH + 1
        scrollView.frame = NSRect(x: 0, y: listBottom, width: width, height: totalRowsH)
        if !entries.isEmpty {
            listContainer.scroll(NSPoint(x: 0, y: 0))
        }
        emptyTitle.frame = NSRect(x: 20, y: listBottom + 40, width: width - 40, height: 18)
        emptyHint.frame = NSRect(x: 24, y: listBottom + 10, width: width - 48, height: 28)

        let headerY = listBottom + totalRowsH + 1
        headerSeparator.frame = NSRect(x: 0, y: headerY - 1, width: width, height: 1)
        headerIcon.frame = NSRect(x: 12, y: headerY + 9, width: 15, height: 15)
        headerTitle.frame = NSRect(x: 32, y: headerY + 8, width: 180, height: 17)
        closeButton.frame = NSRect(x: width - 28, y: headerY + 7, width: 20, height: 20)
        shortcutBadge.frame = NSRect(x: width - 78, y: headerY + 8, width: 44, height: 18)

        refreshSelectionAndFooter()
    }

    func select(index: Int) {
        guard !entries.isEmpty else { return }
        let clamped = max(0, min(entries.count - 1, index))
        selectedIndex = clamped
        refreshSelectionAndFooter()
        rowViews[clamped].scrollToVisible(rowViews[clamped].bounds.insetBy(dx: 0, dy: -4))
    }

    func moveSelection(delta: Int) {
        guard !entries.isEmpty else { return }
        let count = entries.count
        let next = (selectedIndex + delta % count + count) % count
        select(index: next)
    }

    func setOptionHeld(_ held: Bool) {
        guard optionHeld != held else { return }
        optionHeld = held
        refreshSelectionAndFooter()
    }

    func pickSelected(copyOnly: Bool) {
        guard !entries.isEmpty, selectedIndex < entries.count else { return }
        pick(index: selectedIndex, copyOnly: copyOnly)
    }

    func pick(index: Int, copyOnly: Bool) {
        guard index >= 0, index < entries.count else { return }
        onPick?(entries[index], copyOnly)
    }

    private func refreshSelectionAndFooter() {
        for (idx, row) in rowViews.enumerated() {
            row.setSelected(idx == selectedIndex, optionHeld: optionHeld)
        }
        if entries.isEmpty {
            footerHint.stringValue = "Esc to close"
            footerHint.font = .systemFont(ofSize: 11)
        } else if optionHeld {
            footerHint.stringValue = "Click or ↩ to copy · Esc to close"
            footerHint.font = .systemFont(ofSize: 11, weight: .semibold)
        } else {
            footerHint.stringValue = "Click or ↩ to paste · Hold ⌥ to copy · Esc to close"
            footerHint.font = .systemFont(ofSize: 11)
        }
    }

    @objc private func closePressed() {
        onClose?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            backdrop.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
            headerSeparator.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            footerSeparator.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            shortcutBadge.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Borderless floating panel for Recent dictations. Stays `.nonactivatingPanel` when
/// the open-only CGEventTap is active (zero focus steal from browsers or popovers),
/// and can become key as a fallback when Accessibility is not granted.
final class RecentDictationsPanel: NSPanel {
    var allowKey = false
    var onKeyEvent: ((UInt16, NSEvent.ModifierFlags) -> Bool)?
    var onModifiersChanged: ((NSEvent.ModifierFlags) -> Void)?

    override var canBecomeKey: Bool { allowKey }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onKeyEvent?(event.keyCode, event.modifierFlags) == true { return }
        super.keyDown(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        onModifiersChanged?(event.modifierFlags)
        super.flagsChanged(with: event)
    }
}

/// Owns the global shortcut (`⌃⌥V`), caret-anchored floating menu, keyboard/mouse
/// selection, and paste/copy dispatch for Recent dictations (#225).
final class RecentDictationsController: NSObject, NSWindowDelegate {
    private let historyURL: () -> URL
    private let readCaretAnchor: (@escaping (Pill.Focus?) -> Void) -> Void
    private let paster: RecentDictationsPaster
    private let shortcut: GlobalHotKey.Shortcut

    private var hotKey: GlobalHotKey?
    private var panel: RecentDictationsPanel?
    private var menuView: RecentDictationsView?
    private var previousApp: NSRunningApplication?
    private var activatedSelf = false
    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var appSwitchObserver: NSObjectProtocol?
    private var anchorTimeoutTimer: Timer?
    private var openGeneration = 0

    /// Injectable focus lookup timeout (80 ms) so a hung browser never delays opening.
    var anchorTimeout: TimeInterval = 0.08
    var opacity: CGFloat = 1
    /// Disabled in unit tests so `open()` never activates `NSApp` or installs global taps.
    var installLiveMonitors = true
    /// Injectable previous-app activation hook for unit tests verifying focus-loss dismissal.
    var activateApp: (NSRunningApplication) -> Void = { $0.activate(options: []) }
    var isOpen: Bool { panel?.isVisible == true }

    init(
        historyURL: @escaping () -> URL,
        readCaretAnchor: @escaping (@escaping (Pill.Focus?) -> Void) -> Void = { Pill.readCaretAnchor(completion: $0) },
        paster: RecentDictationsPaster = RecentDictationsPaster(),
        shortcut: GlobalHotKey.Shortcut = .defaultRecent
    ) {
        self.historyURL = historyURL
        self.readCaretAnchor = readCaretAnchor
        self.paster = paster
        self.shortcut = shortcut
        super.init()
    }

    var shortcutDisplay: String { shortcut.display }

    func startHotKey() {
        guard hotKey == nil else { return }
        guard UserDefaults.standard.string(forKey: "recentDictationsShortcut") != "off" else { return }
        hotKey = GlobalHotKey(shortcut: shortcut) { [weak self] in
            self?.toggle()
        }
    }

    func toggle() {
        if isOpen { close(restoreFocus: true) }
        else { open() }
    }

    func open() {
        close(restoreFocus: false)
        openGeneration += 1
        let generation = openGeneration
        previousApp = NSWorkspace.shared.frontmostApplication
        let mouse = NSEvent.mouseLocation
        let entries = RecentDictationsStore.load(historyURL: historyURL())

        var presented = false
        let presentWith: (Pill.Focus?) -> Void = { [weak self] focus in
            guard let self, self.openGeneration == generation, !presented else { return }
            presented = true
            self.anchorTimeoutTimer?.invalidate()
            self.anchorTimeoutTimer = nil
            self.present(entries: entries, focus: focus, mouse: mouse, installLiveMonitors: self.installLiveMonitors)
        }

        let timer = Timer(timeInterval: anchorTimeout, repeats: false) { _ in
            presentWith(nil)
        }
        RunLoop.main.add(timer, forMode: .common)
        anchorTimeoutTimer = timer

        readCaretAnchor { focus in
            presentWith(focus)
        }
    }

    /// Presents the panel synchronously with explicit `entries` and `focus` (also used by tests).
    @discardableResult
    func present(entries: [RecentDictation], focus: Pill.Focus?, mouse: NSPoint, installLiveMonitors: Bool = true, simulateActivatedFallback: Bool = false) -> RecentDictationsView {
        closePanelOnly()
        let view = RecentDictationsView(entries: entries, shortcutDisplay: shortcut.display)
        view.setOptionHeld(NSEvent.modifierFlags.contains(.option))
        view.onPick = { [weak self] entry, copyOnly in
            self?.choose(entry: entry, copyOnly: copyOnly)
        }
        view.onClose = { [weak self] in
            self?.close(restoreFocus: true)
        }

        let screens = NSScreen.screens.map(\.visibleFrame)
        let fallback = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = RecentDictationsAnchor.origin(
            for: view.frame.size, focus: focus, mouse: mouse, screens: screens, fallbackScreen: fallback)

        let panel = RecentDictationsPanel(
            contentRect: NSRect(origin: origin, size: view.frame.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.alphaValue = opacity
        panel.contentView = view
        panel.delegate = self
        panel.onKeyEvent = { [weak self] code, flags in
            self?.handleKey(keyCode: code, modifiers: flags) ?? false
        }
        panel.onModifiersChanged = { [weak self] flags in
            self?.menuView?.setOptionHeld(flags.contains(.option))
        }

        self.panel = panel
        self.menuView = view
        self.activatedSelf = false

        if installLiveMonitors {
            let tapInstalled = installEventTap()
            installClickOutsideMonitor()
            if tapInstalled {
                // Keep the focused browser / editor active so its caret and popovers stay intact.
                panel.allowKey = false
                panel.orderFrontRegardless()
                installAppSwitchObserver()
            } else {
                // Fallback when Accessibility is unavailable or Secure Input is active.
                panel.allowKey = true
                activatedSelf = true
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
            }
        } else {
            activatedSelf = simulateActivatedFallback
            if simulateActivatedFallback && previousApp == nil {
                previousApp = NSWorkspace.shared.frontmostApplication ?? NSRunningApplication.current
            }
            panel.orderFrontRegardless()
        }
        return view
    }

    /// Pure key-event handler shared by both the open-only `CGEventTap` and fallback `keyDown`.
    @discardableResult
    func handleKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let view = menuView else { return false }
        let optionHeld = modifiers.contains(.option)
        view.setOptionHeld(optionHeld)

        let extraModifiers = modifiers.intersection([.command, .control, .shift])
        switch Int(keyCode) {
        case kVK_Escape where extraModifiers.isEmpty:
            close(restoreFocus: true)
            return true
        case kVK_DownArrow where extraModifiers.isEmpty:
            view.moveSelection(delta: 1)
            return true
        case kVK_UpArrow where extraModifiers.isEmpty:
            view.moveSelection(delta: -1)
            return true
        case kVK_Return where extraModifiers.isEmpty, kVK_ANSI_KeypadEnter where extraModifiers.isEmpty:
            view.pickSelected(copyOnly: optionHeld)
            return true
        case kVK_ANSI_C where modifiers.intersection([.command, .control, .shift, .option]) == .command:
            view.pickSelected(copyOnly: true)
            return true
        default:
            if extraModifiers.isEmpty,
               let digitIndex = Self.digitIndex(for: Int(keyCode)),
               digitIndex < view.entries.count {
                view.pick(index: digitIndex, copyOnly: optionHeld)
                return true
            }
            return false
        }
    }

    private static func digitIndex(for keyCode: Int) -> Int? {
        switch keyCode {
        case kVK_ANSI_1: return 0
        case kVK_ANSI_2: return 1
        case kVK_ANSI_3: return 2
        case kVK_ANSI_4: return 3
        case kVK_ANSI_5: return 4
        case kVK_ANSI_6: return 5
        case kVK_ANSI_7: return 6
        case kVK_ANSI_8: return 7
        case kVK_ANSI_9: return 8
        default: return nil
        }
    }

    private func choose(entry: RecentDictation, copyOnly: Bool) {
        let shouldRestoreApp = activatedSelf
        let targetApp = previousApp
        let targetPID = targetApp?.processIdentifier
        close(restoreFocus: false)
        if copyOnly {
            paster.copy(entry.text)
            if shouldRestoreApp, let targetApp { activateApp(targetApp) }
            return
        }
        if shouldRestoreApp, let targetApp {
            activateApp(targetApp)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [paster] in
                paster.paste(entry.text, expectedPID: targetPID)
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [paster] in
                paster.paste(entry.text, expectedPID: targetPID)
            }
        }
    }

    /// Dismisses the floating menu. Pass `restoreFocus: true` only for explicit user
    /// dismissals (Escape, ✕, shortcut toggle) — never on focus loss or clicking outside,
    /// where reactivating `previousApp` would steal focus from the app the user switched to.
    func close(restoreFocus: Bool = false) {
        openGeneration += 1
        anchorTimeoutTimer?.invalidate()
        anchorTimeoutTimer = nil
        let shouldRestoreApp = restoreFocus && activatedSelf
        let targetApp = previousApp
        closePanelOnly()
        previousApp = nil
        if shouldRestoreApp, let targetApp {
            activateApp(targetApp)
        }
    }

    func teardown() {
        close(restoreFocus: false)
        hotKey?.unregister()
        hotKey = nil
        paster.flushPendingRestore()
    }

    func windowDidResignKey(_ notification: Notification) {
        if activatedSelf { close(restoreFocus: false) }
    }

    private func closePanelOnly() {
        removeEventTap()
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
        if let observer = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appSwitchObserver = nil
        }
        activatedSelf = false
        if let old = panel {
            old.delegate = nil
            old.orderOut(nil)
            old.contentView = nil
            old.close()
        }
        panel = nil
        menuView = nil
    }

    private func installAppSwitchObserver() {
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.close(restoreFocus: false)
        }
    }

    /// Handles clicks outside the floating panel in both other apps (global monitor)
    /// and this process's own windows such as Voice2Text's History window (local monitor),
    /// preserving event delivery to the clicked target.
    @discardableResult
    func handleLocalMouseDown(eventWindow: NSWindow?) -> Bool {
        guard let panel, eventWindow !== panel else { return false }
        close(restoreFocus: false)
        return true
    }

    private func installClickOutsideMonitor() {
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, let panel = self.panel else { return }
            if !panel.frame.contains(NSEvent.mouseLocation) {
                self.close(restoreFocus: false)
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.handleLocalMouseDown(eventWindow: event.window)
            return event
        }
    }

    private func installEventTap() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<RecentDictationsController>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = controller.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            let modifiers = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            if type == .flagsChanged {
                controller.menuView?.setOptionHeld(modifiers.contains(.option))
                return Unmanaged.passUnretained(event)
            }
            guard type == .keyDown else { return Unmanaged.passUnretained(event) }
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let entryCount = controller.menuView?.entries.count ?? 0
            if RecentDictationsController.isMenuKey(keyCode: keyCode, modifiers: modifiers, entryCount: entryCount) {
                DispatchQueue.main.async {
                    _ = controller.handleKey(keyCode: keyCode, modifiers: modifiers)
                }
                return nil  // swallow menu navigation keys so they never leak into the focused field
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapSource = source
        return true
    }

    static func isMenuKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, entryCount: Int) -> Bool {
        let extra = modifiers.intersection([.command, .control, .shift])
        switch Int(keyCode) {
        case kVK_Escape, kVK_DownArrow, kVK_UpArrow, kVK_Return, kVK_ANSI_KeypadEnter:
            return extra.isEmpty
        case kVK_ANSI_C:
            return modifiers.intersection([.command, .control, .shift, .option]) == .command && entryCount > 0
        default:
            if extra.isEmpty, let digit = digitIndex(for: Int(keyCode)), digit < entryCount {
                return true
            }
            return false
        }
    }

    private func removeEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            eventTapSource = nil
        }
    }
}
