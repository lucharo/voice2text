import Foundation
import V2TKeyboardCore
import V2TSpeech

/// The keyboard debug log's `storage` line (#480): what takes the speech models' space, to see what grows from one
/// update to the next. Sizes, dates and the names of model files, never anything said or typed.
enum StorageLog {
  /// Files and copies smaller than this are left out of the line.
  static let smallest: Int64 = 1_000_000

  /// Each model's folder with its biggest files, and Core ML's compiled copies. It walks the disk: call it off the
  /// main actor.
  static func fields(of store: ModelStore, freed: ModelLoads.Tidy? = nil) -> [LogField] {
    let parts = store.usage().parts.map { part -> LogValue in
      var fields: [LogField] = [.init("what", .s(name(part.kind))), mb(part.bytes)]
      if part.usedByAnotherApp { fields.append(.init("other_app", .b(true))) }
      if case .model(let model) = part.kind {
        let folders = (store.models[model] ?? []).filter { ModelStore.bytes(in: $0) > 0 }
        fields.append(.init("in", .list(folders.map { place($0, shared: store.shared) })))
      }
      return .obj(fields)
    }
    var fields: [LogField] = [mb(store.bytes), .init("parts", .list(parts))]
    if let freed { fields += Self.freed(freed) }
    return fields + (store.compiled.map { copies(in: $0) } ?? [])
  }

  static func freed(_ result: ModelLoads.Tidy) -> [LogField] {
    [.init("freed_bytes", .i(Int(result.bytes))), .init("finished_removed", .i(result.finished))]
  }

  /// Core ML's compiled copies in `cache`, biggest first, and what the small ones left out add up to.
  static func copies(in cache: URL) -> [LogField] {
    let all = CompiledCopy.all(in: cache)
    let big = all.filter { $0.bytes >= smallest }.prefix(40)
    let listed = big.map { c -> LogValue in
      var fields: [LogField] = [.init("os", .s(c.system)), .init("id", .s(String(c.name.prefix(8)))), mb(c.bytes)]
      if c.unfinishedBytes > 0 { fields.append(.init("unfinished_mb", .d(megabytes(c.unfinishedBytes)))) }
      if let made = c.made { fields.append(.init("made", .s(made.ISO8601Format()))) }
      if let read = c.read { fields.append(.init("read", .s(read.ISO8601Format()))) }
      return .obj(fields)
    }
    let rest = all.reduce(0) { $0 + $1.bytes } - big.reduce(0) { $0 + $1.bytes }
    return [.init("copies", .list(Array(listed))), .init("copies_n", .i(all.count)), .init("copies_rest_mb", .d(megabytes(rest)))]
  }

  /// The build and the time, which place the line among the others.
  static func build() -> [LogField] {
    [.init("wall", .s(Date().ISO8601Format())), .init("version", .s(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")),
     .init("os", .s(ProcessInfo.processInfo.operatingSystemVersionString))]
  }

  /// The log the app writes to: the keyboard's, in the App Group; nil while the keyboard debug log is off.
  static func current() -> KeyboardDebugLog? {
    guard let until = DebuggingVisibility.keyboardLogUntil(settings: .shared, thisInstall: DebuggingVisibility.install(of: Bundle.main.bundleURL)),
          let directory = KeyboardLogStore.groupDirectory else { return nil }
    let log = KeyboardDebugLog(directory: directory, generation: KeyboardLogStore.generation)
    log.start(until: until)
    return log
  }

  private static func name(_ kind: ModelUsage.Kind) -> String {
    switch kind {
    case .model(let model): model.rawValue
    case .compiled: "compiled"
    case .leftover: "leftover"
    case .shared: "shared"
    }
  }

  /// One folder of a model: v2t's own or the shared one, its dates and its biggest files.
  private static func place(_ folder: URL, shared: URL?) -> LogValue {
    let isShared = shared.map { folder.path.hasPrefix($0.path) } ?? false
    var fields: [LogField] = [.init("folder", .s(isShared ? "shared" : "own"))]
    fields += dates(of: folder)
    fields.append(.init("files", .list(items(in: folder))))
    return .obj(fields)
  }

  private static func items(in folder: URL) -> [LogValue] {
    let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    return found.map { ($0.lastPathComponent, size(of: $0)) }.filter { $0.1 >= smallest }.sorted { $0.1 > $1.1 }.prefix(20)
      .map { .obj([.init("name", .s($0.0)), mb($0.1)]) }
  }

  /// A folder's files, or the file itself.
  private static func size(of item: URL) -> Int64 {
    let inside = ModelStore.bytes(in: item)
    return inside > 0 ? inside : Int64((try? item.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
  }

  private static func dates(of folder: URL) -> [LogField] {
    let v = try? folder.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
    var fields: [LogField] = []
    if let made = v?.creationDate { fields.append(.init("made", .s(made.ISO8601Format()))) }
    if let changed = v?.contentModificationDate { fields.append(.init("changed", .s(changed.ISO8601Format()))) }
    return fields
  }

  private static func mb(_ bytes: Int64) -> LogField { .init("mb", .d(megabytes(bytes))) }
  static func megabytes(_ bytes: Int64) -> Double { (Double(bytes) / 100_000).rounded() / 10 }
}
