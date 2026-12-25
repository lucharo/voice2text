// keys <fn|cmd_r|alt_r> hold <s> [beside]: holds the hotkey, with `beside` typing "a" and pasting next to it; double: taps it twice; tap: once
import AppKit
let named: [String: (CGKeyCode, UInt64)] = ["fn": (63, 0x800000), "cmd_r": (54, 0x100010), "alt_r": (61, 0x80040)]
let (code, flags) = named[CommandLine.arguments[1]]!, source = CGEventSource(stateID: .hidSystemState)
func hotkey(_ down: Bool) {
    let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)!
    e.type = .flagsChanged; e.flags = down ? CGEventFlags(rawValue: flags) : []; e.post(tap: .cghidEventTap)
}
func type(_ key: CGKeyCode, _ flags: CGEventFlags) {
    for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!; e.flags = flags; e.post(tap: .cghidEventTap); usleep(20_000) }
}
let what = CommandLine.arguments[2]
if what == "hold" {
    hotkey(true); let end = Date().addingTimeInterval(Double(CommandLine.arguments[3])!)
    usleep(800_000)
    while Date() < end { if CommandLine.arguments.count > 4 { type(0, []); type(9, .maskCommand) }; usleep(100_000) }
    hotkey(false)
} else {
    for _ in 0..<(what == "double" ? 2 : 1) { hotkey(true); usleep(80_000); hotkey(false); usleep(80_000) }
}
usleep(200_000)
