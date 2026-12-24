import Foundation

/// The program behind the menu: Python's `v2t`, or the Swift one (`engine/`, #370) in an app built to try it.
struct EngineProgram: Equatable {
    let path: String
    /// What comes before the command: `-m v2t` for Python.
    var prefix: [String] = []

    private static let choice = "usesSwiftEngine"

    static func python(_ path: String) -> EngineProgram { EngineProgram(path: path, prefix: ["-m", "v2t"]) }

    /// The Swift one this app holds, if it was built with it.
    static func held(in bundle: URL = Bundle.main.bundleURL) -> EngineProgram? {
        let path = bundle.appendingPathComponent("Contents/MacOS/v2t").path
        return FileManager.default.isExecutableFile(atPath: path) ? EngineProgram(path: path) : nil
    }

    /// The one to run. Python's stays until the menu's switch is on.
    static func chosen(python: String?, held: EngineProgram? = held(), defaults: UserDefaults = .standard) -> EngineProgram? {
        if let held, defaults.bool(forKey: choice) { return held }
        return python.map(EngineProgram.python)
    }

    static func useSwift(_ on: Bool, defaults: UserDefaults = .standard) { defaults.set(on, forKey: choice) }
}
