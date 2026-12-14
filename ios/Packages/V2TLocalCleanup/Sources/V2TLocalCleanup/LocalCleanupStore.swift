import AppleArchive
import CryptoKit
import Foundation
import System

/// The cleanup model's files on the device: whether they are there, how much space they take, installing them from
/// a downloaded archive and deleting them. Everything lives in one folder (`root`): the model's own folder, the
/// archive while it downloads, what a paused download needs to resume, and a staging folder while extracting.
public struct LocalCleanupStore: Sendable {
  public let model: LocalCleanupModel
  public let root: URL

  public init(model: LocalCleanupModel = .qwen25, root: URL = Self.defaultRoot) {
    self.model = model
    self.root = root
  }

  /// Application Support/LocalCleanup, in the app's own container: the keyboard never runs the model.
  public static var defaultRoot: URL { URL.applicationSupportDirectory.appending(path: "LocalCleanup") }

  /// The model's folder: there only once an archive whose checksum matched has been fully extracted.
  public var folder: URL { root.appending(path: model.folder) }
  /// The archive while it downloads and until it is installed.
  public var archive: URL { root.appending(path: model.archiveName) }
  /// What URLSession needs to carry on a download that stopped part way.
  public var resumeData: URL { root.appending(path: model.archiveName + ".resume") }
  var staging: URL { root.appending(path: ".staging") }

  /// Every file the cleaner needs is in the model's folder, each compiled model with its root coremldata.bin.
  public var isReady: Bool {
    model.files.allSatisfy { name in
      let path = folder.appending(path: name)
      let check = name.hasSuffix(".mlmodelc") ? path.appending(path: "coremldata.bin") : path
      return FileManager.default.fileExists(atPath: check.path)
    }
  }

  /// Bytes the model takes on the device, a partial download included.
  public var bytes: Int64 { Self.bytes(in: root) }

  /// Free space a download needs before it starts: the rest of the archive (all of it, less what a paused download
  /// already holds), the extracted model, which sits beside the archive until the archive is deleted, and a reserve
  /// so the phone is not left full.
  public func spaceNeeded(downloadedBytes: Int64 = 0) -> Int64 {
    max(0, model.archiveBytes - downloadedBytes) + model.installedBytes + Self.reserveBytes
  }

  public static let reserveBytes: Int64 = 200_000_000

  /// How much of the archive a paused download already holds, from URLSession's resume data (its
  /// `NSURLSessionResumeBytesReceived`); 0 when there is none or it cannot be read. The data is a keyed archive of a
  /// dictionary on iOS 26 and macOS 26 (a plain property list on older systems).
  public var downloadedBytes: Int64 {
    guard let data = try? Data(contentsOf: resumeData),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { return 0 }
    var info = plist
    if plist["$archiver"] as? String == "NSKeyedArchiver", let u = try? NSKeyedUnarchiver(forReadingFrom: data) {
      u.requiresSecureCoding = false
      // CFNetwork files the dictionary under the literal key "NSKeyedArchiveRootObjectKey", not under that
      // constant's value ("root") as NSKeyedArchiver.archivedData(withRootObject:) does
      info = (u.decodeObject(forKey: "NSKeyedArchiveRootObjectKey") ?? u.decodeObject(forKey: NSKeyedArchiveRootObjectKey)) as? [String: Any] ?? [:]
      u.finishDecoding()
    }
    guard let received = (info["NSURLSessionResumeBytesReceived"] as? NSNumber)?.int64Value else { return 0 }
    return min(max(0, received), model.archiveBytes)
  }

  public enum InstallError: Error, Equatable, LocalizedError {
    case checksumMismatch(expected: String, found: String)
    case incomplete(missing: [String])
    case unreadableArchive

    public var errorDescription: String? {
      switch self {
      case .checksumMismatch: "The download was damaged. Try again."
      case .incomplete: "The download is missing files. Try again."
      case .unreadableArchive: "The download couldn't be opened. Try again."
      }
    }
  }

  /// Checks `archive`'s SHA-256 against the manifest, extracts it to a staging folder, checks every file is there,
  /// then moves the model into place in one rename, so a folder at `folder` is always complete. The archive is
  /// deleted afterwards, and on a checksum mismatch too (a second try downloads it again).
  public func install(from archive: URL) throws {
    let fm = FileManager.default
    let found = try Self.sha256(of: archive)
    guard found == model.sha256 else {
      try? fm.removeItem(at: archive)
      throw InstallError.checksumMismatch(expected: model.sha256, found: found)
    }
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: staging) }
    try Self.extract(archive, to: staging)
    let extracted = LocalCleanupStore(model: model, root: staging)
    let missing = model.files.filter { !fm.fileExists(atPath: extracted.folder.appending(path: $0).path) }
    guard missing.isEmpty, extracted.isReady else { throw InstallError.incomplete(missing: missing) }
    if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
    try fm.moveItem(at: extracted.folder, to: folder)
    try? fm.removeItem(at: archive)
    try? fm.removeItem(at: resumeData)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true  // 600 MB that can be downloaded again
    var root = self.root
    try? root.setResourceValues(values)
  }

  /// Deletes the model, any partial download and anything left from an interrupted install.
  public func delete() throws {
    if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
  }

  /// The archive's SHA-256 as lowercase hex, read a megabyte at a time.
  static func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// Extracts an Apple Archive (any compression `aa` writes) into `folder`. AppleArchive refuses entries whose path
  /// leaves `folder`.
  static func extract(_ archive: URL, to folder: URL) throws {
    guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .readOnly, options: [],
                                                  permissions: FilePermissions(rawValue: 0o644)) else {
      throw InstallError.unreadableArchive
    }
    defer { try? file.close() }
    guard let decompressed = ArchiveByteStream.decompressionStream(readingFrom: file) else { throw InstallError.unreadableArchive }
    defer { try? decompressed.close() }
    guard let decoder = ArchiveStream.decodeStream(readingFrom: decompressed) else { throw InstallError.unreadableArchive }
    defer { try? decoder.close() }
    guard let extractor = ArchiveStream.extractStream(extractingTo: FilePath(folder.path), flags: [.ignoreOperationNotPermitted]) else {
      throw InstallError.unreadableArchive
    }
    defer { try? extractor.close() }
    do { _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor) } catch { throw InstallError.unreadableArchive }
  }

  /// The size on disk of every file under `url`, 0 when it does not exist.
  public static func bytes(in url: URL) -> Int64 {
    let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
    guard let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }
    var total: Int64 = 0
    for case let file as URL in walk {
      guard let v = try? file.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
      total += Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
    }
    return total
  }
}
