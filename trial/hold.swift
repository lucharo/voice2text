// hold <seconds>: holds Right Command that long, as a hand would
import AppKit
func post(_ down: Bool) {
    let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 54, keyDown: down)!
    e.type = .flagsChanged
    e.flags = down ? CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10) : []
    e.post(tap: .cghidEventTap)
}
post(true); usleep(UInt32(Double(CommandLine.arguments[1])! * 1_000_000)); post(false); usleep(200_000)  // an event can die with the process that posted it
