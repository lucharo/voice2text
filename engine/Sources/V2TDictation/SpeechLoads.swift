import Foundation
import V2TStore

/// The engine owns the load, even when no menu app is watching. Only a successful load on a known
/// earlier version lets us call this one the first since an update. Idle warm-ups never change this record.
struct SpeechLoads {
  private let folder: StoreFolder, file: URL, version: String
  private var versions: [String: String]

  init(folder: StoreFolder, version: String) {
    self.folder = folder
    file = folder.run.appendingPathComponent("speech-loads.json")
    let os = ProcessInfo.processInfo.operatingSystemVersion
    self.version = "\(version):\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    versions = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
  }

  func afterUpdate(_ model: String) -> Bool {
    guard let previous = versions[model] else { return false }
    return previous != version
  }

  mutating func loaded(_ model: String) {
    guard versions[model] != version else { return }
    versions[model] = version
    do {
      try folder.makePrivate(folder.run)
      try folder.write(JSONEncoder().encode(versions), to: file)
    } catch { log("Could not remember the speech model version: \(error)") }
  }
}
