import AppKit

/// The rows of the menu's Transcription and Cleanup pickers, one per row of `v2t config --json`'s `models`.
enum ModelMenu {
    /// A picker row: the label, its note in small grey type, ticked when in use, greyed when it cannot be picked.
    /// Its `representedObject` is the `config set` pairs that switch to it.
    static func item(_ row: [String: Any], action: Selector?, target: AnyObject?) -> NSMenuItem {
        let label = row["label"] as? String ?? "?"
        let note = row["note"] as? String ?? ""
        let pairs = (row["set"] as? [[String]] ?? []).flatMap { $0 }
        let enabled = row["available"] as? Bool == true && !pairs.isEmpty
        let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
        item.target = target
        item.representedObject = pairs
        item.state = row["current"] as? Bool == true ? .on : .off
        item.isEnabled = enabled
        // No colour on an enabled label, so the highlighted row draws it in white
        var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0)]
        if !enabled { attributes[.foregroundColor] = NSColor.disabledControlTextColor }
        let title = NSMutableAttributedString(string: label, attributes: attributes)
        if !note.isEmpty { title.append(NSAttributedString(string: "  ")); title.append(secondary(note)) }
        item.attributedTitle = title
        return item
    }

    /// A row for each microphone on offer (`MicrophoneChoice.options`), which saves it.
    static func microphones(_ options: [(id: String, title: String)], selection: String, action: Selector?, target: AnyObject?) -> [NSMenuItem] {
        options.map { item(["label": $0.title, "set": [["audio.device", $0.id]], "available": true, "current": $0.id == selection],
                           action: action, target: target) }
    }

    static func secondary(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.menuFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }
}
