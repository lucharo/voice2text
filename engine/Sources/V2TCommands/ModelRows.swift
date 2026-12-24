import Foundation
import V2TCore
import V2TDictation
import V2TStore

/// The Mac app's model pickers, as `config --json` has them (v2t/models.py): what v2t offers, and how each stands on this Mac.
/// It looks at files only, as the app asks whenever its menu opens.
struct ModelRows {
  let settings: Settings, models: any Models
  /// Ollama's own folder for models.
  let ollama: URL

  private struct Row {
    var id = "", label = "", gigabytes: Double?, isThere: Bool?, isAvailable = true, isInUse = false, isChosen = false, note = ""
    var folder: URL?, change: [(String, String)] = [], requires = ""

    mutating func stand(_ files: ModelFiles?) {
      guard let files else { return }
      let size = String(format: "%.2g GB", Double(files.bytes) / 1e9)
      (gigabytes, isThere) = (Double(files.bytes) / 1e9, files.areThere)
      note = files.areThere ? "\(size), downloaded" : "downloads \(size) on first use"
      if !files.areThere { folder = files.folder }
    }
    mutating func need(_ what: String) { (isAvailable, note) = (false, what) }

    var json: JSONValue {
      [
        "id": .text(id), "label": .text(label), "size_gb": gigabytes.map { .real($0) } ?? .null, "downloaded": isThere.map { .bool($0) } ?? .null,
        "available": .bool(isAvailable), "current": .bool(isInUse), "chosen": .bool(isChosen), "note": .text(note),
        "download_dir": folder.map { .text($0.path) } ?? .null, "set": .list(change.map { .list([.text($0), .text($1)]) }), "requires": .text(requires),
      ]
    }
  }

  var json: JSONValue {
    var rows = [Row(id: "off", label: "Off", isInUse: !settings.cleanupEnabled, change: [("cleanup.enabled", "false")])]
    rows += OfferedCleanup.all.map(row)
    let chosen = settings.offeredCleanup.model, isListed = OfferedCleanup.all.contains(chosen)
    if !isListed, settings.cleanupEnabled {
      rows.append(Row(id: "custom", label: chosen.label, isAvailable: false, isInUse: true, isChosen: true, note: "set in config.toml"))
    }
    return [
      "transcription": .list(OfferedSpeech.allCases.map { row($0).json }), "cleanup": .list(rows.map(\.json)),
      // what the window offers to turn on, where the settings name a model of the user's own
      "cleanup_custom": .text(isListed || settings.cleanupEnabled ? "" : chosen.label),
    ]
  }

  private func row(_ offered: OfferedSpeech) -> Row {
    var row = Row(id: offered.model.isEmpty ? offered.backend : "\(offered.backend):\(offered.model)", label: offered.title)
    row.change = [("transcription.backend", offered.backend), ("transcription.model", offered.model)]
    row.isInUse = settings.offeredSpeech.model == offered
    row.isChosen = row.isInUse
    var its = settings
    (its.backend, its.speechModel) = (offered.backend, offered.model)
    let choice = models.speech(for: its)
    row.stand(choice.files())
    if let needs = choice.needs { row.need(needs) }
    return row
  }

  private func row(_ offered: OfferedCleanup) -> Row {
    var row = Row(id: offered.model.isEmpty ? offered.engine : "\(offered.engine):\(offered.model)", label: offered.title)
    row.change = [("cleanup.enabled", "true"), ("cleanup.engine", offered.engine), ("cleanup.model", offered.model)]
    row.isChosen = settings.offeredCleanup.model == offered
    row.isInUse = row.isChosen && settings.cleanupEnabled
    switch offered {
    case .apple: (row.note, row.requires) = ("built into macOS", "apple-intelligence")  // the app knows whether it is on
    case .ollama(let tag):
      row.gigabytes = 2.5
      let host = URL(string: settings.ollamaURL)?.host ?? settings.ollamaURL
      guard ["localhost", "127.0.0.1", "::1"].contains(host) else {
        row.note = "on \(host)"
        break
      }
      row.isThere = hasPulled(tag)
      if hasPulled(tag) { row.note = "2.5 GB, downloaded" } else { row.need("needs: ollama pull \(tag)") }
    default:
      var its = settings
      (its.cleanupEngine, its.cleanupModel) = (offered.engine, offered.model)
      row.stand(models.cleanup(for: its).files())
    }
    return row
  }

  private func hasPulled(_ tag: String) -> Bool {
    let parts = tag.split(separator: ":", maxSplits: 1), name = parts[0].contains("/") ? parts[0] : "library/\(parts[0])"
    let version = parts.count > 1 ? parts[1] : "latest"
    return FileManager.default.fileExists(atPath: ollama.appendingPathComponent("manifests/registry.ollama.ai/\(name)/\(version)").path)
  }
}
