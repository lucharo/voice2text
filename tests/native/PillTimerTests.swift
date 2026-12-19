import AppKit
import Foundation

// Tests for the recording pill elapsed-time counter (v2t/native/Voice2Text.swift, #305):
// formatting, start-at-zero, tick-driven increments (no refresh-induced jump), width growth
// across digit boundaries, hiding when recording ends, and pixel proof that the counter, the
// red dot and the hands-free chip draw inside the recording pill; then the states in words
// (transcribing, cleaning up, done) and a done pill with no tail.
// Built and run by tests/native/run.zsh against the real Pill slice of Voice2Text.swift.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

func renderRGBA(_ view: NSView) -> (width: Int, height: Int, bytes: [UInt8]) {
    let w = max(1, Int(ceil(view.bounds.width * 2)))
    let h = max(1, Int(ceil(view.bounds.height * 2)))
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: w, pixelsHigh: h,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32)!
    rep.size = view.bounds.size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.clear.setFill()
    view.bounds.fill()
    view.draw(view.bounds)
    NSGraphicsContext.restoreGraphicsState()
    let ptr = rep.bitmapData!
    return (w, h, Array(UnsafeBufferPointer(start: ptr, count: w * h * 4)))
}

func opaquePixelCount(in img: (width: Int, height: Int, bytes: [UInt8]), xRange: Range<Int>) -> Int {
    var count = 0
    let lo = max(0, xRange.lowerBound)
    let hi = min(img.width, xRange.upperBound)
    for y in 0..<img.height {
        for x in lo..<hi {
            if img.bytes[(y * img.width + x) * 4 + 3] > 20 { count += 1 }
        }
    }
    return count
}

func runTests() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    // 1. formatElapsed covers zero, seconds, minutes, two-digit minutes, hours, and negative clamp.
    do {
        check(PillView.formatElapsed(-5) == "0:00", "negative clamps to 0:00")
        check(PillView.formatElapsed(0) == "0:00", "0 s -> 0:00")
        check(PillView.formatElapsed(1) == "0:01", "1 s -> 0:01")
        check(PillView.formatElapsed(14) == "0:14", "14 s -> 0:14")
        check(PillView.formatElapsed(59) == "0:59", "59 s -> 0:59")
        check(PillView.formatElapsed(60) == "1:00", "60 s -> 1:00")
        check(PillView.formatElapsed(65) == "1:05", "65 s -> 1:05")
        check(PillView.formatElapsed(599) == "9:59", "599 s -> 9:59")
        check(PillView.formatElapsed(600) == "10:00", "600 s -> 10:00")
        check(PillView.formatElapsed(3600) == "1:00:00", "3600 s -> 1:00:00")
        check(PillView.formatElapsed(3661) == "1:01:01", "3661 s -> 1:01:01")
        print("ok   formatElapsed formats m:ss and h:mm:ss cleanly")
    }

    // 2. Counter starts at 0:00 on recording begin, advances only on tick(), widens across digit boundaries,
    //    and disappears when recording ends.
    do {
        var clock: TimeInterval = 100
        let view = PillView()
        view.now = { clock }
        var sizeChanges = 0
        view.onSizeChange = { sizeChanges += 1 }

        view.style = .cursorBubble
        view.begin()
        view.phase = "recording"
        check(view.showsRecordingTimer, "timer visible while recording")
        check(view.recordingSeconds == 0 && view.recordingTimerText == "0:00", "starts at 0:00")
        let widthAtZero = view.compactSize.width
        check(widthAtZero == view.pillBodyWidth, "the time sits inside the pill, which is as wide as its body")
        view.handsFree = true
        check(view.compactSize.width > widthAtZero, "hands-free widens the pill by its chip")
        view.handsFree = false

        // Moving the clock without calling tick() does not jump the displayed second (no refresh jitter).
        clock = 104.9
        check(view.recordingSeconds == 0, "clock advance alone does not change displayed second before tick()")

        view.tick()
        check(view.recordingSeconds == 4 && view.recordingTimerText == "0:04", "tick advances to 0:04")
        check(sizeChanges == 0, "0:00 -> 0:04 keeps the same width without resize")

        clock = 114.2
        view.tick()
        check(view.recordingTimerText == "0:14", "tick advances to 0:14")

        // Crossing 9:59 -> 10:00 widens the chip and fires onSizeChange.
        clock = 700.0
        view.tick()
        check(view.recordingTimerText == "10:00", "tick advances to 10:00")
        check(view.compactSize.width > widthAtZero, "10:00 widens the pill")
        check(sizeChanges >= 1, "widening across digit boundary triggers onSizeChange")

        // Crossing 1:00:00 widens further.
        let widthAt10m = view.compactSize.width
        clock = 3700.0
        view.tick()
        check(view.recordingTimerText == "1:00:00", "tick advances to 1:00:00")
        check(view.compactSize.width > widthAt10m, "1:00:00 widens the pill further")

        // Recording ends -> timer goes away immediately in transcribing, cleaning, cancelled, idle.
        for nextPhase in ["transcribing", "cleaning", "cancelled", "idle"] {
            view.phase = nextPhase
            check(!view.showsRecordingTimer, "timer hidden in phase \(nextPhase)")
            check(view.compactSize.width == view.pillBodyWidth, "width returns to pill body in phase \(nextPhase)")
        }

        // Next recording resets cleanly to 0:00.
        clock = 4000.0
        view.begin()
        view.phase = "recording"
        check(view.recordingSeconds == 0 && view.recordingTimerText == "0:00", "second recording resets to 0:00")
        print("ok   recording timer starts at 0:00, ticks deterministically, widens cleanly, and hides on end")
    }

    // 3. Rendering check: the dot at the left, the time at the right end, and the hands-free chip, all inside
    //    the recording pill; the states after it named in words; a done pill with no tail.
    do {
        var clock: TimeInterval = 50
        let view = PillView()
        view.now = { clock }
        view.style = .cursorBubble
        view.tailBelow = true
        view.tailX = 20
        view.begin()
        view.phase = "recording"
        for lvl in [0.02, 0.05, 0.12, 0.08, 0.15, 0.04, 0.10] {
            view.push(lvl)
            clock += 2.0
            view.tick()
        }
        check(view.recordingTimerText == "0:14", "reached 0:14, got \(view.recordingTimerText)")
        view.frame = NSRect(origin: .zero, size: view.compactSize)
        let recImg = renderRGBA(view)
        check(recImg.width == Int(view.pillBodyWidth * 2), "nothing is drawn beside the pill: one capsule")

        // red: R high, G and B low, in the dot's square at the left
        func redPixels(_ img: (width: Int, height: Int, bytes: [UInt8]), _ xs: Range<Int>) -> Int {
            var count = 0
            for y in 0..<img.height {
                for x in max(0, xs.lowerBound)..<min(img.width, xs.upperBound) {
                    let i = (y * img.width + x) * 4
                    if img.bytes[i + 3] > 200 && img.bytes[i] > 180 && img.bytes[i + 1] < 120 && img.bytes[i + 2] < 120 { count += 1 }
                }
            }
            return count
        }
        // light: the white text of the time, near the right end
        func lightPixels(_ img: (width: Int, height: Int, bytes: [UInt8]), _ xs: Range<Int>) -> Int {
            var count = 0
            for y in 0..<img.height {
                for x in max(0, xs.lowerBound)..<min(img.width, xs.upperBound) {
                    let i = (y * img.width + x) * 4
                    if img.bytes[i] > 140 && img.bytes[i + 1] > 140 && img.bytes[i + 2] > 140 { count += 1 }
                }
            }
            return count
        }
        let dotPx = redPixels(recImg, 28..<(28 + Int(PillView.dot * 2)))
        check(dotPx > 60, "the red recording dot draws at the pill's left (px=\(dotPx))")
        let rightEnd = Int((view.pillBodyWidth - 14) * 2)
        let timerPx = lightPixels(recImg, (rightEnd - Int(view.timerWidth * 2))..<rightEnd)
        check(timerPx > 60, "the time draws inside the pill at its right end (px=\(timerPx))")

        view.handsFree = true
        view.hotkeyName = "fn"
        view.frame = NSRect(origin: .zero, size: view.compactSize)
        let freeImg = renderRGBA(view)
        let chipPx = lightPixels(freeImg, (rightEnd + 4)..<(Int((view.pillBodyWidth - 14) * 2)))
        check(chipPx > 100, "hands-free draws its \"fn to stop\" chip at the right end (px=\(chipPx))")
        view.handsFree = false

        for (state, words) in [("transcribing", "Transcribing"), ("cleaning", "Cleaning up")] {
            view.phase = state
            view.frame = NSRect(origin: .zero, size: view.compactSize)
            check(view.bounds.width == view.pillBodyWidth && view.pillBodyWidth > 116,
                  "\(state) is wide enough to say \"\(words)\"")
            check(redPixels(renderRGBA(view), 0..<Int(view.bounds.width * 2)) == 0, "\(state) has no recording dot")
        }
        let cleaningWidth = view.pillBodyWidth
        clock += 7.3
        view.tick()
        check(view.pillBodyWidth == cleaningWidth, "the cleanup's count never changes the pill's width")

        view.phase = "done"
        view.doneText = "Pasted · 41 words"
        check(!view.hasTail && view.compactSize.height == 34, "done has no tail: it no longer points at the caret")
        view.frame = NSRect(origin: .zero, size: view.compactSize)
        check(lightPixels(renderRGBA(view), 0..<Int(view.bounds.width * 2)) > 200, "done draws its check and words")
        print("ok   dot, time and hands-free chip draw inside the recording pill; states in words; done has no tail")

        // what the done pill says, from the engine's status
        // as the menu app reads status.json
        let json = #"{"state": "idle", "delivered": {"words": 41, "seconds": 0.4}}"#
        let pasted = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        check(PillView.doneText(from: "delivering", to: "idle", status: pasted) == "Pasted · 41 words", "a paste says its words")
        check(PillView.doneText(from: "recording", to: "idle", status: pasted) == "Pasted · 41 words",
              "a fast dictation whose statuses coalesced (recording, then idle) still says it")
        check(PillView.doneText(from: "idle", to: "idle", status: pasted) == nil, "a second read of the same status says nothing")
        check(PillView.doneText(from: "cleaning", to: "idle", status: ["state": "idle"]) == nil, "no paste, nothing to say")
        check(PillView.doneText(from: "delivering", to: "idle", status: ["delivered": ["words": 1]]) == "Pasted · 1 word",
              "one word is singular")
        print("ok   the done pill's words come from the paste, once")
    }
}

@main
struct PillTimerTestRunner {
    static func main() {
        runTests()
        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
        print("all pill timer tests passed")
    }
}
