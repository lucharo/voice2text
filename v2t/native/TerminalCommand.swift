import Foundation

/// `v2t` in Terminal: a link in ~/.local/bin to the engine in the app. Only where there is no `v2t` yet, Homebrew's or uv's
/// say, or where it is one of ours that is out of date: a link to an app that has gone, or the engine in Python of 0.9.1 and
/// older, which uv installed for the app and which does not know every setting of today's.
enum TerminalCommand {
    static func link(
        to engine: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
        others: [String] = ["/opt/homebrew/bin", "/usr/local/bin"]
    ) throws {
        let files = FileManager.default, folder = home.appendingPathComponent(".local/bin"), link = folder.appendingPathComponent("v2t")
        // not from the disk image, nor from where macOS runs an app it was not moved out of
        let applications = ["/Applications/", home.path + "/Applications/"]
        guard applications.contains(where: engine.path.hasPrefix), files.isExecutableFile(atPath: engine.path) else { return }
        guard !others.contains(where: { files.fileExists(atPath: $0 + "/v2t") }) else { return }
        if files.fileExists(atPath: link.path), !isInPython(link) { return }  // a dead link does not exist
        if (try? files.destinationOfSymbolicLink(atPath: link.path)) != nil { try files.removeItem(at: link) }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: engine)
    }

    /// Whether `link` is uv's to a voice2text that has the engine in Python (v2t/app.py).
    private static func isInPython(_ link: URL) -> Bool {
        guard let program = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), program.hasSuffix("/voice2text/bin/v2t") else { return false }
        let tool = URL(fileURLWithPath: program).deletingLastPathComponent().deletingLastPathComponent(), library = tool.appendingPathComponent("lib")
        let pythons = (try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? []
        return pythons.contains { FileManager.default.fileExists(atPath: library.path + "/\($0)/site-packages/v2t/app.py") }
    }
}
