import AppleArchive
import CryptoKit
import Foundation
import System
import Testing
@testable import V2TLocalCleanup

/// Installing the model from its archive, checking it, deleting it, and downloading the archive.
struct StoreTests {
  let tmp = FileManager.default.temporaryDirectory.appending(path: "v2t-local-cleanup-\(UUID().uuidString)")
  var root: URL { tmp.appending(path: "LocalCleanup") }

  /// A model folder as make_archive.sh packs it, with tiny stand-in files: each compiled model a folder with its
  /// coremldata.bin and weights. `leaveOut` drops one file.
  func modelFolder(leaveOut: String? = nil) throws -> URL {
    let src = tmp.appending(path: "src")
    let folder = src.appending(path: LocalCleanupModel.qwen25.folder)
    for name in LocalCleanupModel.qwen25.files where name != leaveOut {
      if name.hasSuffix(".mlmodelc") {
        try write("weights of \(name)", to: folder.appending(path: "\(name)/weights/weight.bin"))
        try write("header", to: folder.appending(path: "\(name)/coremldata.bin"))
      } else {
        try write("{}", to: folder.appending(path: name))
      }
    }
    try write("Apache-2.0", to: folder.appending(path: "LICENSE"))
    return src
  }

  func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  /// An Apple Archive of `src`'s contents with the fields make_archive.sh keeps (type, path, mode, data).
  func archive(_ src: URL) throws -> URL {
    let out = tmp.appending(path: "model.aar")
    let file = try #require(ArchiveByteStream.fileStream(path: FilePath(out.path), mode: .writeOnly, options: [.create, .truncate],
                                                         permissions: FilePermissions(rawValue: 0o644)))
    let compressed = try #require(ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file))
    let encoder = try #require(ArchiveStream.encodeStream(writingTo: compressed))
    try encoder.writeDirectoryContents(archiveFrom: FilePath(src.path), keySet: try #require(ArchiveHeader.FieldKeySet("TYP,PAT,MOD,DAT")))
    try encoder.close()
    try compressed.close()
    try file.close()
    return out
  }

  func sha256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
  }

  /// The real manifest with this archive's checksum.
  func store(for archive: URL) throws -> LocalCleanupStore {
    let m = LocalCleanupModel.qwen25
    let model = LocalCleanupModel(displayName: m.displayName, folder: m.folder, embeddings: m.embeddings, chunks: m.chunks,
                                  lmHead: m.lmHead, tokenizerFiles: m.tokenizerFiles, archiveBytes: 1, sha256: try sha256(archive),
                                  installedBytes: 1, url: archive, contextLength: m.contextLength, batchSize: m.batchSize)
    return LocalCleanupStore(model: model, root: root)
  }

  @Test func nothingDownloadedIsNotReadyAndTakesNoSpace() {
    let s = LocalCleanupStore(root: root)
    #expect(!s.isReady)
    #expect(s.bytes == 0)
  }

  @Test func installingAMatchingArchiveMakesItReadyAndRemovesTheArchive() throws {
    let a = try archive(try modelFolder())
    let s = try store(for: a)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: a, to: s.archive)

    try s.install(from: s.archive)

    #expect(s.isReady)
    #expect(try String(contentsOf: s.folder.appending(path: "qwen25_lm_head_lut6.mlmodelc/weights/weight.bin"), encoding: .utf8)
      == "weights of qwen25_lm_head_lut6.mlmodelc")
    #expect(!FileManager.default.fileExists(atPath: s.archive.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == [s.model.folder])
    #expect(s.bytes > 0)
  }

  @Test func aDamagedArchiveIsRefusedAndDeleted() throws {
    let a = try archive(try modelFolder())
    let s = try store(for: a)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var bytes = try Data(contentsOf: a)
    bytes[bytes.count / 2] ^= 0xFF
    try bytes.write(to: s.archive)

    #expect(throws: LocalCleanupStore.InstallError.checksumMismatch(expected: s.model.sha256, found: try sha256(s.archive))) {
      try s.install(from: s.archive)
    }
    #expect(!s.isReady)
    #expect(!FileManager.default.fileExists(atPath: s.archive.path))
  }

  /// The checksum matches (the manifest would be wrong), but a file is missing: nothing is put in place.
  @Test func anArchiveMissingAFileIsNotInstalled() throws {
    let a = try archive(try modelFolder(leaveOut: "tokenizer.json"))
    let s = try store(for: a)

    #expect(throws: LocalCleanupStore.InstallError.incomplete(missing: ["tokenizer.json"])) { try s.install(from: a) }
    #expect(!s.isReady)
    #expect(!FileManager.default.fileExists(atPath: s.folder.path))
    #expect(!FileManager.default.fileExists(atPath: s.staging.path))
  }

  @Test func aCompiledModelWithoutItsCoreMLDataIsNotReady() throws {
    let a = try archive(try modelFolder())
    let s = try store(for: a)
    try s.install(from: a)
    try FileManager.default.removeItem(at: s.folder.appending(path: "qwen25_embeddings.mlmodelc/coremldata.bin"))

    #expect(!s.isReady)
  }

  @Test func deleteRemovesTheModelAndAnyPartialDownload() throws {
    let a = try archive(try modelFolder())
    let s = try store(for: a)
    try s.install(from: a)
    try write("partial", to: s.archive)
    try write("resume", to: s.resumeData)

    try s.delete()

    #expect(!s.isReady)
    #expect(s.bytes == 0)
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }

  @Test func downloadsTheArchiveIntoTheStoreWithProgress() async throws {
    let a = try archive(try modelFolder())
    let s = try store(for: a)
    let seen = Progress()

    try await LocalCleanupDownload(store: s) { seen.add($0) }.run()

    #expect(try sha256(s.archive) == s.model.sha256)
    #expect(seen.last == 1)
    try s.install(from: s.archive)
    #expect(s.isReady)
  }

  @Test func aMissingFileFailsTheDownloadAndKeepsNothing() async throws {
    let s = LocalCleanupStore(model: .qwen25.with(url: tmp.appending(path: "nowhere.aar")), root: root)
    await #expect(throws: (any Error).self) { try await LocalCleanupDownload(store: s) { _ in }.run() }
    #expect(!FileManager.default.fileExists(atPath: s.archive.path))
  }

  /// A fresh download needs room for the whole archive, the extracted model beside it and the reserve.
  @Test func aFreshDownloadNeedsRoomForTheArchiveAndTheModel() {
    let s = LocalCleanupStore(root: root)
    #expect(s.downloadedBytes == 0)
    #expect(s.spaceNeeded(downloadedBytes: s.downloadedBytes)
      == s.model.archiveBytes + s.model.installedBytes + LocalCleanupStore.reserveBytes)
  }

  /// A paused download already holds part of the archive on the device: only the rest needs room.
  @Test func aResumedDownloadNeedsRoomOnlyForTheRest() throws {
    let s = LocalCleanupStore(root: root)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    // as URLSession writes it on macOS 26 and iOS 26: a keyed archive of the dictionary under the key
    // "NSKeyedArchiveRootObjectKey" (ResumeTests reads URLSession's own)
    let info: NSDictionary = ["NSURLSessionResumeBytesReceived": NSNumber(value: Int64(500_000_000)), "NSURLSessionDownloadURL": "https://example.com/x"]
    let archiver = NSKeyedArchiver(requiringSecureCoding: false)
    archiver.encode(info, forKey: "NSKeyedArchiveRootObjectKey")
    archiver.finishEncoding()
    try archiver.encodedData.write(to: s.resumeData)
    #expect(s.downloadedBytes == 500_000_000)
    // a keyed archive under Foundation's root key
    try NSKeyedArchiver.archivedData(withRootObject: info, requiringSecureCoding: false).write(to: s.resumeData)
    #expect(s.downloadedBytes == 500_000_000)
    // and as older systems wrote it: a plain property list
    try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: s.resumeData)

    #expect(s.downloadedBytes == 500_000_000)
    #expect(s.spaceNeeded(downloadedBytes: s.downloadedBytes)
      == s.model.archiveBytes - 500_000_000 + s.model.installedBytes + LocalCleanupStore.reserveBytes)
  }

  @Test func unreadableResumeDataCountsAsNothingDownloaded() throws {
    let s = LocalCleanupStore(root: root)
    try write("not a property list", to: s.resumeData)
    #expect(s.downloadedBytes == 0)
  }

  /// An error page, or a refused resume, starts again from the beginning; a cancel or no network keeps what a
  /// later try resumes from.
  @Test func whichResumeFailuresStartAgain() {
    #expect(LocalCleanupDownload.restartable(LocalCleanupDownload.Failure.http(403)))
    #expect(LocalCleanupDownload.restartable(URLError(.cannotDecodeContentData)))
    #expect(!LocalCleanupDownload.restartable(URLError(.cancelled)))
    #expect(!LocalCleanupDownload.restartable(URLError(.notConnectedToInternet)))
    #expect(!LocalCleanupDownload.restartable(URLError(.networkConnectionLost)))
    #expect(!LocalCleanupDownload.restartable(CancellationError()))
  }
}

/// Progress values reported from URLSession's queue.
final class Progress: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Double] = []
  func add(_ v: Double) { lock.lock(); values.append(v); lock.unlock() }
  var last: Double? { lock.lock(); defer { lock.unlock() }; return values.last }
}
