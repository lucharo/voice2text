import Foundation

/// `v2t` in Terminal: a link in ~/.local/bin to the engine in the app. Only where there is no `v2t` yet, Homebrew's or uv's
/// say, or where the link is to an app that has gone.
enum TerminalCommand {
    static func link(
        to engine: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
        others: [String] = ["/opt/homebrew/bin", "/usr/local/bin"]
    ) throws {
        let files = FileManager.default, folder = home.appendingPathComponent(".local/bin"), link = folder.appendingPathComponent("v2t")
        // not from the disk image, nor from where macOS runs an app it was not moved out of
        let applications = ["/Applications/", home.path + "/Applications/"]
        guard applications.contains(where: engine.path.hasPrefix), files.isExecutableFile(atPath: engine.path) else { return }
        guard !([folder.path] + others).contains(where: { files.fileExists(atPath: $0 + "/v2t") }) else { return }  // a dead link does not exist
        if (try? files.destinationOfSymbolicLink(atPath: link.path)) != nil { try files.removeItem(at: link) }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: engine)
    }
}
