import AppKit
import Foundation

/// Tests `MenuAppModeView` (per-app processing mode menu row, #233), and with
/// `--render <path.png>` renders two real `MenuAppModeView` instances at 2× Retina
/// for visual inspection.
@main
struct MenuAppModeTests {
    static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fail(message) }
    }

    static func main() {
        _ = NSApplication.shared

        let twoModes = [
            ProcessingModeOption(id: "none", title: "Raw"),
            ProcessingModeOption(id: "cleanup", title: "Cleanup"),
        ]

        // 1) Initial selection and callback dispatch on the main queue
        var chosen: [String] = []
        let ghostty = MenuAppModeView(
            appName: "Ghostty",
            subtitle: "Terminal / editor default",
            appIcon: NSWorkspace.shared.icon(forFile: "/System/Applications/Utilities/Terminal.app"),
            modes: twoModes,
            selectedModeID: "none",
            enabled: true,
            onSelect: { chosen.append($0) }
        )
        check(ghostty.selectedModeID == "none", "expected initial selection none, got \(String(describing: ghostty.selectedModeID))")
        ghostty.selectMode("cleanup")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        check(chosen == ["cleanup"], "expected onSelect(cleanup), got \(chosen)")
        check(ghostty.selectedModeID == "cleanup", "expected selectedModeID cleanup after click")

        ghostty.selectMode("none")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        check(chosen == ["cleanup", "none"], "expected onSelect(none), got \(chosen)")
        print("ok   initial selection and mode switching invoke onSelect")

        // 2) Disabled state when global cleanup is off
        let disabled = MenuAppModeView(
            appName: "Slack",
            subtitle: "Cleanup is off globally",
            appIcon: nil,
            modes: twoModes,
            selectedModeID: "none",
            enabled: false,
            onSelect: { _ in }
        )
        let segmented = findSegmented(in: disabled)
        check(segmented != nil && segmented?.isEnabled == false, "expected segmented control disabled when enabled=false")
        print("ok   disabled state greys out segmented control")

        // 3) Extensible to three modes (e.g. future command mode)
        let threeModes = [
            ProcessingModeOption(id: "none", title: "Raw"),
            ProcessingModeOption(id: "cleanup", title: "Cleanup"),
            ProcessingModeOption(id: "command", title: "Command"),
        ]
        var thirdPicked = ""
        let extensible = MenuAppModeView(
            appName: "Terminal",
            subtitle: "Custom for this app",
            appIcon: nil,
            modes: threeModes,
            selectedModeID: "command",
            enabled: true,
            onSelect: { thirdPicked = $0 }
        )
        check(extensible.selectedModeID == "command", "expected 3-mode view to select command")
        check(findSegmented(in: extensible)?.segmentCount == 3, "expected 3 segments")
        extensible.selectMode("cleanup")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        check(thirdPicked == "cleanup", "expected 3-mode callback to report cleanup")
        print("ok   extensible to additional processing modes")

        // 4) Dual overrides (both bundle ID and display name) are cleared or deduplicated atomically
        let dualOverrides = [
            "Ghostty": "cleanup",
            "com.mitchellh.ghostty": "cleanup",
            "Slack": "none",
        ]
        let clearBoth = PerAppModeSettings.settingPairs(
            appName: "Ghostty",
            bundleID: "com.mitchellh.ghostty",
            chosenMode: "none",
            defaultMode: "none",
            overrides: dualOverrides
        )
        check(
            clearBoth == ["cleanup.apps.com.mitchellh.ghostty", "default", "cleanup.apps.Ghostty", "default"],
            "expected selecting default mode to clear both overrides, got \(clearBoth)"
        )
        let resetBoth = PerAppModeSettings.resetPairs(
            appName: "Ghostty",
            bundleID: "com.mitchellh.ghostty",
            overrides: dualOverrides
        )
        check(
            resetBoth == ["cleanup.apps.com.mitchellh.ghostty", "default", "cleanup.apps.Ghostty", "default"],
            "expected reset to clear both overrides, got \(resetBoth)"
        )
        let setAndDedupe = PerAppModeSettings.settingPairs(
            appName: "Ghostty",
            bundleID: "com.mitchellh.ghostty",
            chosenMode: "cleanup",
            defaultMode: "none",
            overrides: dualOverrides
        )
        check(
            setAndDedupe == ["cleanup.apps.com.mitchellh.ghostty", "cleanup", "cleanup.apps.Ghostty", "default"],
            "expected non-default selection to keep bundle key and clear duplicate name key, got \(setAndDedupe)"
        )
        print("ok   dual bundle-ID + name overrides clear and deduplicate atomically")

        // Optional: --render <output.png> writes a 2x Retina offscreen render of the real menu rows.
        if let idx = CommandLine.arguments.firstIndex(of: "--render"),
           idx + 1 < CommandLine.arguments.count {
            renderPreview(to: CommandLine.arguments[idx + 1], modes: twoModes)
        }

        print("all 4 menu app mode cases passed")
    }

    static func findSegmented(in view: NSView) -> NSSegmentedControl? {
        if let seg = view as? NSSegmentedControl { return seg }
        for child in view.subviews {
            if let hit = findSegmented(in: child) { return hit }
        }
        return nil
    }

    static func renderPreview(to path: String, modes: [ProcessingModeOption]) {
        // Render light + dark macOS menu cards side-by-side at 2x Retina at the real
        // 280 pt menu width (matching MenuHeaderView / MenuTilesView), each showing
        // a terminal (raw default) and a messaging/mail app (cleanup default).
        let cardW: CGFloat = 280
        let pad: CGFloat = 20
        let gap: CGFloat = 20
        let headerH: CGFloat = 30
        let rowH: CGFloat = 48
        let sepH: CGFloat = 13
        let cardH: CGFloat = 12 + headerH + rowH + sepH + rowH + 12
        let canvasW = pad * 2 + cardW * 2 + gap
        let canvasH = pad * 2 + cardH + 22

        func appIcon(candidates: [String], fallbackSymbol: String) -> NSImage? {
            for candidate in candidates where FileManager.default.fileExists(atPath: candidate) {
                let raw = NSWorkspace.shared.icon(forFile: candidate)
                let size = NSSize(width: 20, height: 20)
                return NSImage(size: size, flipped: false) { rect in
                    raw.draw(in: rect)
                    return true
                }
            }
            return NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: nil)
        }

        let termIcon = appIcon(
            candidates: ["/Applications/Ghostty.app", "/System/Applications/Utilities/Terminal.app"],
            fallbackSymbol: "terminal"
        )
        let chatIcon = appIcon(
            candidates: ["/Applications/Slack.app", "/System/Applications/Messages.app", "/Applications/Safari.app"],
            fallbackSymbol: "message"
        )
        let chatAppName = FileManager.default.fileExists(atPath: "/Applications/Slack.app")
            ? "Slack"
            : (FileManager.default.fileExists(atPath: "/System/Applications/Messages.app") ? "Messages" : "Safari")

        func makeCard(appearanceName: NSAppearance.Name, caption: String) -> NSView {
            let wrap = NSView(frame: NSRect(x: 0, y: 0, width: cardW, height: cardH + 22))
            let appearance = NSAppearance(named: appearanceName)
            wrap.appearance = appearance

            let cap = NSTextField(labelWithString: caption)
            cap.font = .systemFont(ofSize: 11, weight: .medium)
            cap.textColor = appearanceName == .darkAqua ? NSColor(calibratedWhite: 0.95, alpha: 1.0) : NSColor(calibratedWhite: 0.12, alpha: 1.0)
            cap.frame = NSRect(x: 4, y: cardH + 4, width: cardW - 8, height: 16)
            wrap.addSubview(cap)

            let card = NSView(frame: NSRect(x: 0, y: 0, width: cardW, height: cardH))
            card.wantsLayer = true
            let isDark = appearanceName == .darkAqua
            card.layer?.backgroundColor = (isDark
                ? NSColor(calibratedWhite: 0.16, alpha: 1.0)
                : NSColor(calibratedWhite: 0.97, alpha: 1.0)).cgColor
            card.layer?.cornerRadius = 10
            card.layer?.borderWidth = 1
            card.layer?.borderColor = (isDark
                ? NSColor(calibratedWhite: 1.0, alpha: 0.14)
                : NSColor(calibratedWhite: 0.0, alpha: 0.12)).cgColor
            card.appearance = appearance

            // Context row mimicking the "Cleanup   Qwen3.5-2B" menu item right above MenuAppModeView
            let topY = cardH - 12 - headerH
            let cleanupTitle = NSTextField(labelWithString: "Cleanup")
            cleanupTitle.font = .menuFont(ofSize: 13)
            cleanupTitle.textColor = .labelColor
            cleanupTitle.frame = NSRect(x: 14, y: topY + 6, width: 110, height: 18)
            card.addSubview(cleanupTitle)

            let cleanupVal = NSTextField(labelWithString: "Qwen3.5-2B ›")
            cleanupVal.font = .menuFont(ofSize: 13)
            cleanupVal.textColor = .secondaryLabelColor
            cleanupVal.alignment = .right
            cleanupVal.frame = NSRect(x: cardW - 140, y: topY + 6, width: 126, height: 18)
            card.addSubview(cleanupVal)

            let row1 = MenuAppModeView(
                appName: "Ghostty",
                subtitle: "Raw by default",
                appIcon: termIcon,
                modes: modes,
                selectedModeID: "none",
                enabled: true,
                onSelect: { _ in }
            )
            row1.frame = NSRect(x: 0, y: topY - rowH, width: cardW, height: rowH)
            row1.appearance = appearance
            card.addSubview(row1)

            let divider = NSView(frame: NSRect(x: 14, y: topY - rowH - 7, width: cardW - 28, height: 1))
            divider.wantsLayer = true
            divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
            card.addSubview(divider)

            let row2 = MenuAppModeView(
                appName: chatAppName,
                subtitle: "Default",
                appIcon: chatIcon,
                modes: modes,
                selectedModeID: "cleanup",
                enabled: true,
                onSelect: { _ in }
            )
            row2.frame = NSRect(x: 0, y: 12, width: cardW, height: rowH)
            row2.appearance = appearance
            card.addSubview(row2)

            wrap.addSubview(card)
            return wrap
        }

        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: canvasW, height: canvasH))
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor(calibratedWhite: 0.50, alpha: 1.0).cgColor

        let light = makeCard(appearanceName: .aqua, caption: "Light · Ghostty (Raw) vs \(chatAppName) (Cleanup)")
        light.frame.origin = NSPoint(x: pad, y: pad)
        canvas.addSubview(light)

        let dark = makeCard(appearanceName: .darkAqua, caption: "Dark · Ghostty (Raw) vs \(chatAppName) (Cleanup)")
        dark.frame.origin = NSPoint(x: pad + cardW + gap, y: pad)
        canvas.addSubview(dark)

        // Attach to an offscreen window so AppKit resolves dynamic colors and Auto Layout cleanly.
        let win = NSWindow(
            contentRect: canvas.bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.contentView = canvas
        canvas.layoutSubtreeIfNeeded()

        let scale = 2
        let pixW = Int(canvasW) * scale
        let pixH = Int(canvasH) * scale
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixW,
            pixelsHigh: pixH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { fail("could not allocate bitmap") }
        rep.size = canvas.bounds.size
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            fail("could not encode PNG")
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            fail("could not write \(path): \(error)")
        }
        print("rendered \(path) (\(pixW)x\(pixH))")
    }
}
