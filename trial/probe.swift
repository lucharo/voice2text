// does macOS's count of modifier changes tell a release from other keys being typed?
import AppKit
let source = CGEventSource(stateID: .hidSystemState), hid = CGEventSourceStateID.hidSystemState
func count(_ s: CGEventSourceStateID = .hidSystemState) -> UInt32 { CGEventSource.counterForEventType(s, eventType: .flagsChanged) &+ CGEventSource.counterForEventType(s, eventType: .keyUp) }
var both = count(.combinedSessionState)
var last = count()
func say(_ what: String, _ flag: CGEventFlags) { let now = count(), c = count(.combinedSessionState); print("SAY \(what): flag \(CGEventSource.flagsState(hid).contains(flag)), changes and key-ups hid +\(now &- last) session +\(c &- both)"); last = now; both = c }
func post(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags, modifier: Bool = false, tap: CGEventTapLocation = .cghidEventTap) {
    let e = CGEvent(keyboardEventSource: modifier ? source : nil, virtualKey: code, keyDown: down)!
    if modifier { e.type = .flagsChanged }
    e.flags = flags; e.post(tap: tap); usleep(150_000)
}
for (name, code, flag, side) in [("fn", 63, CGEventFlags.maskSecondaryFn, 0), ("cmd_r", 54, .maskCommand, 0x10), ("alt_r", 61, .maskAlternate, 0x40)] as [(String, CGKeyCode, CGEventFlags, UInt64)] {
    let held = CGEventFlags(rawValue: flag.rawValue | side)
    post(code, true, held, modifier: true); say("\(name) down", flag)
    post(0, true, []); post(0, false, []); say("  a typed", flag)
    post(9, true, .maskCommand); post(9, false, .maskCommand); say("  pasted", flag)
    post(0, true, [], tap: .cgSessionEventTap); post(0, false, [], tap: .cgSessionEventTap); say("  a typed in the session", flag)
    post(56, true, [held, .maskShift], modifier: true); say("  shift down", flag); post(56, false, held, modifier: true); say("  shift up", flag)
    post(code, false, [], modifier: true); say("\(name) up", flag)
}
