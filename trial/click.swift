// click <x> <y>: a mouse click at that part (0 to 1) of the main screen. For GitHub's throwaway Macs only.
import CoreGraphics
import Foundation
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] != nil else { exit(1) }
let a = CommandLine.arguments, b = CGDisplayBounds(CGMainDisplayID())
let p = CGPoint(x: b.width * Double(a[1])!, y: b.height * Double(a[2])!)
for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
    CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap); usleep(80_000)
}
