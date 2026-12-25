// what macOS says of each hotkey while it is down, and after other keys are posted beside it, as v2t's own paste is
import AppKit
let source = CGEventSource(stateID: .hidSystemState)
func post(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags, modifier: Bool = false, plain: Bool = false) {
    let e = CGEvent(keyboardEventSource: plain ? nil : source, virtualKey: code, keyDown: down)!
    if modifier { e.type = .flagsChanged }
    e.flags = flags; e.post(tap: .cghidEventTap); usleep(150_000)
}
func say(_ what: String, _ code: CGKeyCode, _ flag: CGEventFlags) {
    var line = "SAY \(what):"
    for (name, state) in [("hid", CGEventSourceStateID.hidSystemState), ("all", .combinedSessionState)] {
        line += " \(name) key \(CGEventSource.keyState(state, key: code)) flag \(CGEventSource.flagsState(state).contains(flag));"
    }
    print(line)
}
let keys: [(String, CGKeyCode, CGEventFlags, UInt64)] = [
    ("fn", 63, .maskSecondaryFn, 0), ("cmd_r", 54, .maskCommand, 0x10), ("cmd_l", 55, .maskCommand, 0x8), ("alt_r", 61, .maskAlternate, 0x40),
    ("alt_l", 58, .maskAlternate, 0x20), ("ctrl_r", 62, .maskControl, 0x2000), ("ctrl_l", 59, .maskControl, 0x1),
]
for (name, code, flag, side) in keys {
    say("\(name) before", code, flag)
    post(code, true, CGEventFlags(rawValue: flag.rawValue | side), modifier: true); say("\(name) down", code, flag)
    post(0, true, []); post(0, false, []); say("\(name) down, a typed beside it", code, flag)
    post(9, true, .maskCommand, plain: true); post(9, false, .maskCommand, plain: true); say("\(name) down, v2t's paste beside it", code, flag)
    usleep(500_000); say("\(name) down, 0.5 s later", code, flag)
    post(code, false, [], modifier: true); say("\(name) up", code, flag)
}
