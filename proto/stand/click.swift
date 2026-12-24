// click <control>: a real mouse click on a control of the open panel, found by where it is in it.
import AppKit
let wanted = CommandLine.arguments[1]
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
let panels = windows.compactMap { w -> CGRect? in
    guard w[kCGWindowOwnerName as String] as? String == "Voice2Text", let b = w[kCGWindowBounds as String],
          let r = CGRect(dictionaryRepresentation: b as! CFDictionary), r.width == 340, r.height > 150 else { return nil }
    return r
}
guard let p = panels.first else { print("SAY no panel to click", wanted, "in"); exit(1) }
// from the top (header, last dictation) or from the bottom (tiles, the row of places), as notices push the rest down
let spots: [String: (CGFloat, CGFloat)] = [
    "Switch": (297, 38), "Copy": (304, 99), "Speech": (88, -148), "Cleanup": (252, -148), "Microphone": (88, -90),
    "Pill": (252, -90), "History": (48, -34), "Dictionary": (129, -34), "Settings": (210, -34), "More": (291, -34),
]
let s = spots[wanted]!, at = CGPoint(x: p.minX + s.0, y: s.1 > 0 ? p.minY + s.1 : p.maxY + s.1)
for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(120_000)
}
print("SAY clicked", wanted, "at", Int(at.x), Int(at.y), "panel", Int(p.width), "x", Int(p.height), "may post:", CGPreflightPostEventAccess())
