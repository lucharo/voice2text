import Foundation

/// Tests the settings the menu's per-app modes write (#233).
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
        // Dual overrides (both bundle ID and display name) are cleared or deduplicated atomically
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
    }
}
