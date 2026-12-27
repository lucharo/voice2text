import Foundation

/// What the speech models take on the device, by what it is.
public struct ModelUsage: Equatable, Sendable {
  public enum Kind: Hashable, Sendable {
    /// A model's downloaded files, whether or not this device is still offered it.
    case model(SpeechEngine.Model)
    /// Core ML's compiled copies for the Neural Engine, of every Core ML model this app loads.
    case compiled
    /// Files in this app's own folder that belong to no model it knows.
    case leftover
    /// The same in the folder it shares with other apps: they may be another app's, so v2t never deletes them.
    case shared
  }

  public struct Part: Equatable, Sendable {
    public let kind: Kind
    public let bytes: Int64
    /// Another app that shares the folder has loaded this model from it.
    public let usedByAnotherApp: Bool

    public init(kind: Kind, bytes: Int64, usedByAnotherApp: Bool = false) {
      self.kind = kind
      self.bytes = bytes
      self.usedByAnotherApp = usedByAnotherApp
    }
  }

  public var parts: [Part] = []
  public var bytes: Int64 { parts.reduce(0) { $0 + $1.bytes } }
  /// Whether deleting the speech models frees anything: what other apps use, or may use, stays.
  public var canFree: Bool { parts.contains { $0.kind != .shared && !$0.usedByAnotherApp } }

  public init(parts: [Part] = []) { self.parts = parts }

  public subscript(kind: Kind) -> Part? { parts.first { $0.kind == kind } }
}

/// One model Core ML compiled for the Neural Engine, as its cache keeps it (`<system build>/<hash>/<hash>.bundle`).
/// The name is Core ML's own hash of the model, so it says nothing about the user.
public struct CompiledCopy: Equatable, Sendable {
  /// The build of iOS it was compiled on; a copy from another build is never read again.
  public let system: String
  public let name: String
  public let bytes: Int64
  /// Bytes of compilations that never finished (`*.tmp.*`): iOS ended the app meanwhile.
  public let unfinishedBytes: Int64
  public let made: Date?
  /// The last time any of its files was read, as the file system recorded it.
  public let read: Date?

  /// Every copy in `cache` (com.apple.e5rt.e5bundlecache), biggest first.
  public static func all(in cache: URL) -> [CompiledCopy] {
    folders(in: cache).flatMap { system in
      folders(in: system).map { copy in
        var read: Date?
        let halves = folders(in: copy).filter { $0.lastPathComponent.contains(".tmp.") }
        let bytes = ModelStore.bytes(in: copy) { read = max(read ?? $0, $0) }
        return CompiledCopy(system: system.lastPathComponent, name: copy.lastPathComponent, bytes: bytes,
                            unfinishedBytes: halves.reduce(0) { $0 + ModelStore.bytes(in: $1) },
                            made: (try? copy.resourceValues(forKeys: [.creationDateKey]))?.creationDate, read: read)
      }
    }
    .sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
  }

  fileprivate static func folders(in url: URL) -> [URL] {
    let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
    return items.filter(plainFolder)
  }

  fileprivate static func plainFolder(_ url: URL) -> Bool {
    let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    return values?.isDirectory == true && values?.isSymbolicLink == false
  }
}

extension ModelStore {
  /// The space by what takes it, leaving out what takes none. `folders` add up to the same total.
  public func usage() -> ModelUsage {
    var parts: [ModelUsage.Part] = []
    for model in SpeechEngine.Model.allCases {
      let bytes = (models[model] ?? []).reduce(0) { $0 + Self.bytes(in: $1) }
      parts.append(.init(kind: .model(model), bytes: bytes, usedByAnotherApp: isUsedByAnotherApp(model)))
    }
    let known = models.values.joined()
    for folder in folders {
      let total = Self.bytes(in: folder)
      guard !same(folder, compiled) else { parts.append(.init(kind: .compiled, bytes: total)); continue }
      let inside = known.filter { $0.isInside(folder) }.reduce(0) { $0 + Self.bytes(in: $1) }
      parts.append(.init(kind: same(folder, shared) ? .shared : .leftover, bytes: total - inside))
    }
    return ModelUsage(parts: parts.filter { $0.bytes > 0 })
  }

  /// Only the private Core ML cache, never a download. Require an exact match on disk for kern.osversion:
  /// if Core ML ever changes how it names build folders, leave the whole cache alone.
  func tidyCompiledCopies(before cutoff: Date, runningBuild: String?) -> Int64 {
    let buildName = #/[0-9]+[A-Z][0-9]+[a-z]?/#
    guard let compiled, let runningBuild, runningBuild.wholeMatch(of: buildName) != nil,
          CompiledCopy.plainFolder(compiled), CompiledCopy.plainFolder(compiled.deletingLastPathComponent()),
          !same(compiled, shared), shared.map({ !compiled.isInside($0) }) ?? true else { return 0 }
    let systems = CompiledCopy.folders(in: compiled)
    guard let current = systems.first(where: { $0.lastPathComponent == runningBuild }) else { return 0 }

    var freed: Int64 = 0
    func remove(_ folder: URL) {
      let size = Self.bytes(in: folder)
      do { try FileManager.default.removeItem(at: folder); freed += size } catch { return }
    }
    for system in systems where system.lastPathComponent != runningBuild && system.lastPathComponent.wholeMatch(of: buildName) != nil {
      remove(system)
    }
    for copy in CompiledCopy.folders(in: current) {
      for bundle in CompiledCopy.folders(in: copy) where Self.canDiscard(bundle, before: cutoff) { remove(bundle) }
    }
    return freed
  }

  /// The only rule for this build. Never infer staleness from age, model path or an unfinished sibling:
  /// removing a finished bundle can break a later prediction, even after the model has loaded.
  private static func canDiscard(_ bundle: URL, before cutoff: Date) -> Bool {
    guard bundle.lastPathComponent.wholeMatch(of: #/[^.]+\.tmp\.[^.]+\.bundle/#) != nil,
          let dates = try? bundle.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]),
          let made = dates.creationDate, let changed = dates.contentModificationDate else { return false }
    return made < cutoff && changed < cutoff
  }

  /// Whether another app that shares the folder has loaded `model` from it: its mark of a first load is there.
  public func isUsedByAnotherApp(_ model: SpeechEngine.Model) -> Bool {
    (models[model] ?? []).contains { folder in
      let items = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      return items.contains { $0.hasPrefix(Self.loadedMarkerPrefix + "-") && $0 != loadedMarker.lastPathComponent }
    }
  }

  /// Deletes one model's downloaded files, wherever they are, unless another app uses them.
  public func delete(_ model: SpeechEngine.Model) throws {
    guard !isUsedByAnotherApp(model) else { return }
    for folder in models[model] ?? [] { try Self.remove(folder) }
  }

  /// Deletes the files in this app's own folder that belong to no model it knows.
  public func deleteLeftovers() throws {
    let known = Array(models.values.joined())
    for folder in folders where !same(folder, compiled) && !same(folder, shared) { try Self.removeAll(in: folder, except: known) }
  }

  private func same(_ a: URL, _ b: URL?) -> Bool { a.standardizedFileURL.path == b?.standardizedFileURL.path }

  /// Removes what is in `folder`, down to the folders in `kept`, which stay whole.
  private static func removeAll(in folder: URL, except kept: [URL]) throws {
    for item in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
      if kept.contains(where: { $0.standardizedFileURL.path == item.standardizedFileURL.path }) { continue }
      if kept.contains(where: { $0.isInside(item) }) { try removeAll(in: item, except: kept) } else { try remove(item) }
    }
  }
}

extension URL {
  func isInside(_ folder: URL) -> Bool { standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/") }
}
