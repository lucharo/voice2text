// tool <s> <linger ms>: holds Right Command that long, then quits after so many ms, as the test tool did (0) and as it should
import AppKit
func post(_ down: Bool) {
    let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 54, keyDown: down)!
    e.type = .flagsChanged; e.flags = down ? CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10) : []
    e.post(tap: .cghidEventTap)
}
post(true); usleep(UInt32(Double(CommandLine.arguments[1])! * 1_000_000)); post(false); usleep(UInt32(CommandLine.arguments[2])! * 1000)
