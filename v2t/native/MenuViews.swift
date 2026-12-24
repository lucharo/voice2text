import AppKit

/// One selectable per-app processing mode (`none` -> "Raw", `cleanup` -> "Cleanup",
/// extensible for future modes such as a terminal command mode).
struct ProcessingModeOption {
    let id: String
    let title: String
}

/// Computes the atomic `v2t config set` `[key, value, ...]` pairs for changing or
/// resetting an app's processing mode (#233).
///
/// Clears *all* matching override keys (both bundle ID and display name) whenever
/// resetting to `defaultMode`, and deduplicates them when saving a non-default
/// override, so a surviving name override can never shadow a deleted bundle-ID override.
enum PerAppModeSettings {
    static func matchingKeys(
        appName: String,
        bundleID: String?,
        overrides: [String: String]
    ) -> [String] {
        let bundleLower = bundleID?.trimmingCharacters(in: .whitespaces).lowercased()
        let nameLower = appName.trimmingCharacters(in: .whitespaces).lowercased()
        var bundleHits: [String] = []
        var nameHits: [String] = []
        for key in overrides.keys.sorted() {
            let norm = key.trimmingCharacters(in: .whitespaces).lowercased()
            if let bundleLower, !bundleLower.isEmpty, norm == bundleLower {
                bundleHits.append(key)
            } else if !nameLower.isEmpty, norm == nameLower {
                nameHits.append(key)
            }
        }
        return bundleHits + nameHits
    }

    static func settingPairs(
        appName: String,
        bundleID: String?,
        chosenMode: String,
        defaultMode: String,
        overrides: [String: String]
    ) -> [String] {
        let matched = matchingKeys(appName: appName, bundleID: bundleID, overrides: overrides)
        if chosenMode == defaultMode {
            if matched.isEmpty {
                return ["cleanup.apps.\(appName)", "default"]
            }
            return matched.flatMap { ["cleanup.apps.\($0)", "default"] }
        }
        let primary = matched.first ?? appName
        var pairs = ["cleanup.apps.\(primary)", chosenMode]
        for extra in matched.dropFirst() {
            pairs += ["cleanup.apps.\(extra)", "default"]
        }
        return pairs
    }

    static func resetPairs(
        appName: String,
        bundleID: String?,
        overrides: [String: String]
    ) -> [String] {
        let matched = matchingKeys(appName: appName, bundleID: bundleID, overrides: overrides)
        if matched.isEmpty {
            return ["cleanup.apps.\(appName)", "default"]
        }
        return matched.flatMap { ["cleanup.apps.\($0)", "default"] }
    }
}

/// The menu-bar icon with a small arrow in its lower right, as Tailscale marks an update.
func badgedForUpdate(_ base: NSImage) -> NSImage {
    let size = base.size
    let image = NSImage(size: size, flipped: false) { rect in
        base.draw(in: rect)
        let diameter = size.height * 0.62
        let badge = NSRect(x: size.width - diameter + 1, y: -1, width: diameter, height: diameter)
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSBezierPath(ovalIn: badge.insetBy(dx: -1.5, dy: -1.5)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: nil)?.draw(in: badge)
        return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Update available"
    return image
}
