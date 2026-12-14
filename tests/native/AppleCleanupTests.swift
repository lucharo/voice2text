import AppKit
import Foundation

/// Tests the Apple Intelligence cleanup's Mac side (#129, v2t/native/AppleCleanup.swift): which Cleanup picker rows
/// show with and without Apple Intelligence, the picker's menu item for Apple's row, and the `--apple-cleanup`
/// helper's line protocol with a stand-in model. With `--render <rows.json> <out-prefix>` it also draws the picker's
/// rows (as `ModelMenu.item` builds them, from `models.cleanup` rows) in light and dark at 2x, as
/// `<out-prefix>-light.png` and `<out-prefix>-dark.png`.
@main
struct AppleCleanupTests {
    static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fail(message) }
    }

    static func row(_ id: String, current: Bool = false, chosen: Bool = false, requires: String = "") -> [String: Any] {
        [
            "id": id, "label": id == "apple" ? "Apple Intelligence (on this Mac)" : id, "available": true,
            "current": current, "chosen": chosen, "note": id == "apple" ? "built into macOS" : "",
            "requires": requires,
            "set": [["cleanup.enabled", "true"], ["cleanup.engine", id], ["cleanup.model", ""]],
        ]
    }

    static func ids(_ rows: [[String: Any]]) -> [String] { rows.map { $0["id"] as? String ?? "?" } }

    static func main() async {
        if let index = CommandLine.arguments.firstIndex(of: "--render") {
            render(rowsPath: CommandLine.arguments[index + 1], prefix: CommandLine.arguments[index + 2])
            return
        }
        _ = NSApplication.shared
        let apple = row("apple", requires: CleanupRows.appleIntelligence)
        let rows = [row("off"), row("mlx", current: true, chosen: true), apple]

        // 1) Apple's row shows only where Apple Intelligence is available
        check(ids(CleanupRows.visible(rows, availability: "available")) == ["off", "mlx", "apple"],
              "available: expected every row")
        check(ids(CleanupRows.visible(rows, availability: "appleIntelligenceNotEnabled")) == ["off", "mlx"],
              "unavailable: expected Apple's row hidden")

        // 2) ... unless it is the one config.toml asks for: kept, ticked, not pickable, saying why
        let inUse = [row("off"), row("mlx"), row("apple", current: true, chosen: true, requires: CleanupRows.appleIntelligence)]
        let kept = CleanupRows.visible(inUse, availability: "deviceNotEligible")
        check(ids(kept) == ["off", "mlx", "apple"], "in use: expected Apple's row kept, got \(ids(kept))")
        check(kept[2]["available"] as? Bool == false, "in use: expected Apple's row not pickable")
        check(kept[2]["note"] as? String == "Apple Intelligence unavailable: deviceNotEligible",
              "in use: expected the reason as the note, got \(kept[2]["note"] ?? "nil")")
        let chosenWhileOff = [row("off", current: true), row("apple", chosen: true, requires: CleanupRows.appleIntelligence)]
        check(ids(CleanupRows.visible(chosenWhileOff, availability: "modelNotReady")) == ["off", "apple"],
              "chosen while cleanup is off: expected Apple's row kept")

        // 3) The whole models section: only its cleanup rows change, and a list without Apple's row asks nothing
        let models: [String: Any] = ["transcription": [row("parakeet")], "cleanup": rows, "cleanup_custom": ""]
        let filtered = CleanupRows.filtered(models) { "appleIntelligenceNotEnabled" }
        check(ids(filtered["cleanup"] as? [[String: Any]] ?? []) == ["off", "mlx"], "filtered: expected Apple's row gone")
        check(ids(filtered["transcription"] as? [[String: Any]] ?? []) == ["parakeet"], "filtered: transcription changed")
        var asked = false
        _ = CleanupRows.filtered(["cleanup": [row("off"), row("mlx")]]) { asked = true; return "available" }
        check(!asked, "filtered: availability checked for a list without Apple's row")

        // 4) This Mac's answer is one of the two kinds, and isAvailable agrees with it
        let availability = AppleIntelligence.availability
        check(!availability.isEmpty, "availability: empty")
        check(AppleIntelligence.isAvailable == (availability == "available"), "isAvailable disagrees with \(availability)")
        print("this Mac: Apple Intelligence \(availability)")

        // 5) The picker's menu item for Apple's row, pickable and not
        let item = ModelMenu.item(apple, action: nil, target: nil)
        check(item.attributedTitle?.string == "Apple Intelligence (on this Mac)  built into macOS",
              "menu item: got \(item.attributedTitle?.string ?? "nil")")
        check(item.isEnabled && item.state == .off, "menu item: expected enabled and unticked")
        check(item.representedObject as? [String] == ["cleanup.enabled", "true", "cleanup.engine", "apple", "cleanup.model", ""],
              "menu item: expected the config pairs")
        let unavailable = ModelMenu.item(kept[2], action: nil, target: nil)
        check(!unavailable.isEnabled && unavailable.state == .on, "menu item in use, unavailable: expected ticked and greyed")

        // 6) The helper answers each request line with the model's text, in order
        let calls = Calls()
        let server = AppleCleanupServer { instructions, prompt, maxTokens in
            await calls.add("\(instructions)|\(prompt)|\(maxTokens)")
            if prompt == "boom" { throw NSError(domain: "fake", code: 7) }
            if prompt == "slow" { try await Task.sleep(for: .seconds(10)) }
            return prompt.uppercased()
        }
        var input = [
            #"{"instructions": "rules", "prompt": "so um yes", "max_tokens": 64}"#, "  ",
            #"{"instructions": "rules", "prompt": "boom", "max_tokens": 64}"#,
            #"{"prompt": "no instructions"}"#,
        ][...]
        var output: [[String: Any]] = []
        await server.serve(lines: { input.popFirst() }, write: { line in
            output.append((try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]) ?? [:])
        })
        check(output.count == 3, "serve: expected 3 answers (the blank line skipped), got \(output.count)")
        check(output[0]["text"] as? String == "SO UM YES" && output[0]["seconds"] is Double,
              "serve: expected the model's text and its seconds, got \(output[0])")
        check((output[1]["error"] as? String)?.contains("fake") == true, "serve: expected the model's error, got \(output[1])")
        check((output[2]["error"] as? String)?.hasPrefix("bad request") == true, "serve: expected bad request, got \(output[2])")
        let seen = await calls.all
        check(seen == ["rules|so um yes|64", "rules|boom|64"], "serve: the model saw \(seen)")

        // 7) ... and gives up on a chunk at its timeout
        var timed = server
        timed.timeout = .seconds(1)
        let timeout = await timed.answer(#"{"instructions": "rules", "prompt": "slow", "max_tokens": 64}"#)
        check(timeout == #"{"error":"timeout1s"}"#, "timeout: got \(timeout)")

        print("AppleCleanupTests: all checks passed")
    }

    actor Calls {
        var all: [String] = []
        func add(_ call: String) { all.append(call) }
    }

    /// Draws the picker rows as a menu would, offscreen: a tick, the title with its note, on a menu-coloured panel.
    static func render(rowsPath: String, prefix: String) {
        _ = NSApplication.shared
        guard let data = FileManager.default.contents(atPath: rowsPath),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { fail("render: \(rowsPath) holds no rows") }
        for (name, appearanceName, panel) in [
            ("light", NSAppearance.Name.aqua, NSColor(white: 0.96, alpha: 1)),
            ("dark", NSAppearance.Name.darkAqua, NSColor(white: 0.17, alpha: 1)),
        ] {
            let items = CleanupRows.visible(rows, availability: "available").map { ModelMenu.item($0, action: nil, target: nil) }
            let rowHeight: CGFloat = 22, inset: CGFloat = 6
            let width = (items.map { ($0.attributedTitle?.size().width ?? 0) }.max() ?? 200) + 48
            let size = NSSize(width: width, height: CGFloat(items.count) * rowHeight + inset * 2)
            guard let appearance = NSAppearance(named: appearanceName),
                  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
                                                pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                bytesPerRow: 0, bitsPerPixel: 0)
            else { fail("render: no bitmap") }
            bitmap.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            appearance.performAsCurrentDrawingAppearance {
                panel.setFill()
                NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 8, yRadius: 8).fill()
                for (index, item) in items.enumerated() {
                    let y = size.height - inset - CGFloat(index + 1) * rowHeight
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor,
                    ]
                    if item.state == .on { NSAttributedString(string: "✓", attributes: attributes).draw(at: NSPoint(x: 10, y: y + 3)) }
                    // an enabled title carries no colour (the menu draws it); give it the label colour here
                    let title = NSMutableAttributedString(attributedString: item.attributedTitle ?? NSAttributedString())
                    title.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: title.length)) { value, range, _ in
                        if value == nil { title.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range) }
                    }
                    title.draw(at: NSPoint(x: 26, y: y + 3))
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            let path = "\(prefix)-\(name).png"
            guard let png = bitmap.representation(using: .png, properties: [:]),
                  FileManager.default.createFile(atPath: path, contents: png)
            else { fail("render: could not write \(path)") }
            print("rendered \(path)")
        }
    }
}
