import AppKit
import Foundation

// Tests for the recording pill elapsed-time counter (v2t/native/Voice2Text.swift, #305):
// formatting, start-at-zero, tick-driven increments (no refresh-induced jump), width growth
// across digit boundaries, hiding when recording ends, and pixel proof that the counter
// draws beside the recording pill and disappears after recording ends.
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

    do {
        var wait = SpeechWait()
        check(wait.update(phase: "loading-stt", since: nil, afterUpdate: true) == nil && wait.label == nil, "startup isn't a dictation")
        check(wait.update(phase: "loading-stt", since: 10, afterUpdate: true, now: 10.9) == nil && wait.label == "", "no flash")
        check(wait.update(phase: "transcribing", since: nil, afterUpdate: false) == nil && wait.label == nil, "quick decode keeps waveform")
        check(wait.update(phase: "loading-stt", since: 20, afterUpdate: true, now: 21) == "Loading model after the update… Just a sec!", "update")
        let pill = PillView()
        pill.phase = "transcribing"
        pill.notice = wait.label ?? ""
        let messageWidth = pill.pillBodyWidth
        // A clipped notice already uses the maximum width, so adding text cannot widen it.
        pill.notice += " more"
        check(messageWidth < pill.pillBodyWidth, "the update notice fits without truncation")
        check(wait.update(phase: "loading-stt", since: 20, afterUpdate: true, now: 23) == nil, "no repeated announcement")
        check(wait.update(phase: "transcribing", since: nil, afterUpdate: false) == "Transcribing…", "decode follows load")
        check(wait.update(phase: "transcribing", since: nil, afterUpdate: false) == nil, "decode announced once")
        wait.update(phase: "idle", since: nil, afterUpdate: false)
        check(wait.update(phase: "loading-stt", since: 40, afterUpdate: false, now: 42) == "Loading model…", "idle warm-up")
        wait.update(phase: "cancelled", since: nil, afterUpdate: false)
        check(wait.label == nil, "cancel clears the wait")
    }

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
        check(widthAtZero > view.pillBodyWidth, "compactSize reserves space to the right of pill body")

        // Moving the clock without calling tick() does not jump the displayed second (no refresh jitter).
        clock = 104.9
        check(view.recordingSeconds == 0, "clock advance alone does not change displayed second before tick()")

        view.tick()
        check(view.recordingSeconds == 4 && view.recordingTimerText == "0:04", "tick advances to 0:04")
        check(sizeChanges == 0, "0:00 -> 0:04 keeps same chip width without resize")

        clock = 114.2
        view.tick()
        check(view.recordingTimerText == "0:14", "tick advances to 0:14")

        // Crossing 9:59 -> 10:00 widens the chip and fires onSizeChange.
        clock = 700.0
        view.tick()
        check(view.recordingTimerText == "10:00", "tick advances to 10:00")
        check(view.compactSize.width > widthAtZero, "10:00 widens timer chip")
        check(sizeChanges >= 1, "widening across digit boundary triggers onSizeChange")

        // Crossing 1:00:00 widens further.
        let widthAt10m = view.compactSize.width
        clock = 3700.0
        view.tick()
        check(view.recordingTimerText == "1:00:00", "tick advances to 1:00:00")
        check(view.compactSize.width > widthAt10m, "1:00:00 widens timer chip further")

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

    // 3. Rendering check: timer chip draws in the right-hand region beside the recording pill with
    //    a transparent gap between the pill capsule and the timer chip, and vanishes when transcribing.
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

        let bodyEndPx = Int(view.pillBodyWidth * 2)
        let gapStartPx = bodyEndPx + 2
        let gapEndPx = Int((view.pillBodyWidth + PillView.timerGap) * 2) - 2
        let chipStartPx = Int((view.pillBodyWidth + PillView.timerGap) * 2) + 2
        let chipPixels = opaquePixelCount(in: recImg, xRange: chipStartPx..<recImg.width)
        let gapPixels = opaquePixelCount(in: recImg, xRange: gapStartPx..<gapEndPx)
        check(chipPixels > 200, "timer chip renders visibly to the right of the recording pill (px=\(chipPixels))")
        check(gapPixels == 0, "clean gap separates the recording pill from the timer chip (gapPx=\(gapPixels))")

        // When transcribing, the pill shrinks back and no chip region exists.
        view.phase = "transcribing"
        view.frame = NSRect(origin: .zero, size: view.compactSize)
        check(view.bounds.width == view.pillBodyWidth, "transcribing bounds match body width without timer chip")
        print("ok   timer chip renders beside recording pill with clean gap and disappears on end")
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
