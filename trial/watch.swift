// watch: prints each Right Command change that macOS delivers to a listener of its own, with the time
import AppKit
setvbuf(stdout, nil, _IOLBF, 0)
let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: 1 << CGEventType.flagsChanged.rawValue, callback: { _, type, e, _ in
    if type == .flagsChanged { print(e.getIntegerValueField(.keyboardEventKeycode), e.flags.contains(.maskCommand) ? "down" : "up", Date().timeIntervalSince1970) } else { print("off", type.rawValue) }
    return Unmanaged.passUnretained(e)
}, userInfo: nil)!
CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: true); print("watching"); CFRunLoopRun()
