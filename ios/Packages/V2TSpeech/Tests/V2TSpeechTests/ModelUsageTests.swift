import Foundation
import Testing
@testable import V2TSpeech

/// What takes the speech models' space, part by part, and freeing one part (#480).
struct ModelUsageTests {
  let root = FileManager.default.temporaryDirectory.appending(path: "v2t-usage-\(UUID().uuidString)")
  var shared: URL { root.appending(path: "Group/Models") }
  var own: URL { root.appending(path: "Own/Models") }
  var compiled: URL { root.appending(path: "Caches/com.apple.e5rt.e5bundlecache") }

  func folders(_ name: String) -> [URL] { [shared, own].map { $0.appending(path: name) } }
  var store: ModelStore {
    ModelStore(modelFolder: shared.appending(path: "cohere/q8"), folders: [shared, own, compiled],
               models: [.nemotron: folders("nemotron/coreml"), .parakeet: folders("parakeet"), .cohereNano: folders("cohere/q8")],
               shared: shared, compiled: compiled) { _ in true }
  }

  /// Whole disk blocks, so a file takes exactly its size.
  func write(_ blocks: Int, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 1, count: blocks * 4096).write(to: url)
  }

  /// Nano in use, Nemotron half moved from v2t's own folder, Parakeet from an old version, and files of no known model.
  func fill() throws {
    try write(1, to: shared.appending(path: "cohere/q8/weights.bin"))
    try write(2, to: shared.appending(path: "nemotron/coreml/weights.bin"))
    try write(4, to: own.appending(path: "nemotron/coreml/weights.bin"))
    try write(8, to: own.appending(path: "parakeet/weights.bin"))
    try write(16, to: own.appending(path: "cohere/fp16/weights.bin"))
    try write(32, to: shared.appending(path: "diarizer/weights.bin"))
    try write(64, to: compiled.appending(path: "26A1/AB/CD.bundle/weights.bin"))
  }

  func blocks(_ usage: ModelUsage) -> [ModelUsage.Kind: Int64] {
    Dictionary(uniqueKeysWithValues: usage.parts.map { ($0.kind, $0.bytes / 4096) })
  }

  @Test func everyPartIsCountedOnce() throws {
    try fill()

    let usage = store.usage()

    #expect(blocks(usage) == [.model(.cohereNano): 1, .model(.nemotron): 6, .model(.parakeet): 8, .leftover: 16, .shared: 32, .compiled: 64])
    #expect(usage.bytes == store.bytes)
  }

  @Test func whatTakesNoSpaceHasNoPart() {
    #expect(store.usage() == ModelUsage())
  }

  @Test func deletingOneModelLeavesTheRest() throws {
    try fill()

    try store.delete(.nemotron)

    #expect(blocks(store.usage()) == [.model(.cohereNano): 1, .model(.parakeet): 8, .leftover: 16, .shared: 32, .compiled: 64])
  }

  @Test func anotherAppsMarkKeepsAModel() throws {
    try fill()
    try write(0, to: shared.appending(path: "nemotron/coreml/.v2t-loaded-es.luischav.other"))
    // v2t's own mark, and the one every app wrote before the folder was shared, say nothing about other apps
    try write(0, to: shared.appending(path: "parakeet/.v2t-loaded"))
    try write(0, to: shared.appending(path: "cohere/q8/\(store.loadedMarker.lastPathComponent)"))

    try store.delete(.nemotron)

    #expect(blocks(store.usage())[.model(.nemotron)] == 6)
    #expect(SpeechEngine.Model.allCases.filter { store.isUsedByAnotherApp($0) } == [.nemotron])
  }

  /// Files of no known model go from v2t's own folder; those in the shared one may be another app's.
  @Test func leftoversGoOnlyFromThisAppsOwnFolder() throws {
    try fill()

    try store.deleteLeftovers()

    #expect(blocks(store.usage()) == [.model(.cohereNano): 1, .model(.nemotron): 6, .model(.parakeet): 8, .shared: 32, .compiled: 64])
  }

  /// Core ML's cache: a folder per iOS build, one per model in it, and `*.tmp.*` for a compilation cut short.
  @Test func compiledCopiesAreListedByIOSBuildBiggestFirst() throws {
    try write(3, to: compiled.appending(path: "26A1/AB/CD.bundle/weights.bin"))
    try write(5, to: compiled.appending(path: "26B2/EF/01.bundle/weights.bin"))
    try write(2, to: compiled.appending(path: "26B2/EF/02.tmp.123_456.bundle/weights.bin"))

    let copies = CompiledCopy.all(in: compiled)

    #expect(copies.map(\.system) == ["26B2", "26A1"])
    #expect(copies.map(\.name) == ["EF", "AB"])
    #expect(copies.map { $0.bytes / 4096 } == [7, 3])
    #expect(copies.map { $0.unfinishedBytes / 4096 } == [2, 0])
    #expect(copies.allSatisfy { $0.made != nil && $0.read != nil })
  }

  func tidy(before cutoff: Date, runningBuild: String?) -> Int64 {
    ModelStore.tidyCompiledCopies(in: compiled, shared: shared, runningBuild: runningBuild,
                                  pass: .afterLoad(cutoff: cutoff, since: since)).bytes
  }

  @Test func finishedCopiesSurviveEvenBesideAnUnfinishedOne() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try fill()
    let intact = compiled.appending(path: "26A1/AB/CD.bundle")
    let sibling = compiled.appending(path: "26A1/EF/01.bundle")
    let unfinished = compiled.appending(path: "26A1/EF/01.tmp.123_456.bundle")
    try write(4, to: sibling.appending(path: "weights.bin"))
    try write(2, to: unfinished.appending(path: "weights.bin"))
    let before = store.bytes

    let freed = tidy(before: .distantFuture, runningBuild: "26A1")

    #expect(freed == 2 * 4096)
    #expect([intact, sibling, unfinished].map { ModelStore.bytes(in: $0) / 4096 } == [64, 4, 0])
    #expect(!FileManager.default.fileExists(atPath: unfinished.path))
    #expect(blocks(store.usage()) == [.model(.cohereNano): 1, .model(.nemotron): 6, .model(.parakeet): 8, .leftover: 16, .shared: 32, .compiled: 68])
    #expect(store.usage().bytes == before - freed)
  }

  @Test func onlyOtherBuildFoldersGoAndTheCutoffIsStrict() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let old = compiled.appending(path: "26A1")
    let recent = compiled.appending(path: "26B2a/AB/01.tmp.123_456.bundle")
    try write(8, to: old.appending(path: "AB/01.bundle/weights.bin"))
    try write(4, to: recent.appending(path: "weights.bin"))
    try write(2, to: compiled.appending(path: "26B2a/AB/notes.tmp.123_456/weights.bin"))
    try write(1, to: compiled.appending(path: "unknown/AB/01.bundle/weights.bin"))
    let cutoff = try #require(recent.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)

    let freed = tidy(before: cutoff, runningBuild: "26B2a")

    #expect(freed == 8 * 4096)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(store.bytes == 7 * 4096)
    #expect(tidy(before: .distantPast, runningBuild: "26B2a") == 0)
  }

  @Test func noRecognisedRunningBuildLeavesEvenUnfinishedCopiesAlone() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try write(1, to: compiled.appending(path: "26A1/AB/01.tmp.123_456.bundle/weights.bin"))
    try write(2, to: compiled.appending(path: "unknown/AB/01.tmp.123_456.bundle/weights.bin"))

    for build: String? in [nil, "", "unknown", "26B2"] {
      #expect(tidy(before: .distantFuture, runningBuild: build) == 0)
      #expect(store.bytes == 3 * 4096)
    }
  }

  @Test func tidyWaitsForALoadAndDoesNotRunAgainInThatProcess() async throws {
    clearInstall()
    defer { clearInstall() }
    let build = try #require(ModelLoads.runningBuild())
    let current = compiled.appending(path: "\(build)/AB/CD.bundle/weights.bin")
    let old = compiled.appending(path: build == "26A1" ? "26B2" : "26A1").appending(path: "EF/01.bundle/weights.bin")
    try write(1, to: current)
    try write(2, to: old)
    let loads = launch(), store = store

    let tidy = await loads.loading {
      let task = Task { await loads.tidyOnce(store) }
      let deadline = Date().addingTimeInterval(5)
      while !(await loads.scheduled), Date() < deadline { await Task.yield() }
      #expect(await loads.scheduled)
      #expect(FileManager.default.fileExists(atPath: old.path))
      return task
    }
    #expect(await tidy.value.bytes == 2 * 4096)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    try write(2, to: old)
    #expect(await loads.tidyOnce(store).bytes == 0)
    #expect(store.bytes == 3 * 4096)
  }

  @Test func manualDeleteWaitsForLoadsAndUnloadsCleanupBeforeRemovingCopies() async throws {
    clearInstall()
    defer { clearInstall() }
    try fill()
    let loads = launch(), store = store, cache = compiled
    let finished = root.appending(path: "load-finished"), unloaded = root.appending(path: "cleanup-unloaded")

    let (deletion, nextLoad) = try await loads.loading {
      let deletion = Task {
        try await loads.delete(store) {
          #expect(FileManager.default.fileExists(atPath: finished.path))
          await Task.yield()  // unloading waits on the cleanup engine's queue
          #expect(FileManager.default.fileExists(atPath: cache.path))
          #expect(FileManager.default.createFile(atPath: unloaded.path, contents: nil))
        }
      }
      let deadline = Date().addingTimeInterval(5)
      while !(await loads.deleting), Date() < deadline { await Task.yield() }
      #expect(await loads.deleting)
      #expect(!FileManager.default.fileExists(atPath: unloaded.path))
      let next = Task { await loads.loading { FileManager.default.fileExists(atPath: cache.path) } }
      try Data().write(to: finished)
      return (deletion, next)
    }

    try await deletion.value
    #expect(FileManager.default.fileExists(atPath: unloaded.path))
    #expect(await nextLoad.value == false)
    #expect(!FileManager.default.fileExists(atPath: cache.path))
  }

  @Test func aLinkCannotTakeTheSweepIntoTheSharedFolder() throws {
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let current = compiled.appending(path: "26B2")
    try fm.createDirectory(at: current, withIntermediateDirectories: true)
    try write(1, to: shared.appending(path: "01.tmp.123_456.bundle/weights.bin"))
    try fm.createSymbolicLink(at: current.appending(path: "AB"), withDestinationURL: shared)
    try fm.createSymbolicLink(at: compiled.appending(path: "26A1"), withDestinationURL: shared)

    try write(1, to: shared.appending(path: "02.bundle/weights.bin"))
    #expect(tidy(before: .distantFuture, runningBuild: "26B2") == 0)
    let start = ModelStore.tidyCompiledCopies(in: compiled, shared: shared, runningBuild: "26B2", pass: .beforeFirstLoad(.distantFuture))
    #expect(start.bytes == 0)
    #expect(ModelStore.bytes(in: shared) == 2 * 4096)
    #expect(try fm.destinationOfSymbolicLink(atPath: compiled.appending(path: "26A1").path) == shared.path)
  }

  // A fresh actor with the same suite stands in for each relaunch. Keep the boundary on a whole second so
  // the dates read back from defaults and the file system agree, without sleeps between writes.
  // The suite has one fixed name a test: macOS keeps a file for every name it has seen.
  private var suite: String { "v2t.tests.installs." + (Test.current?.name ?? "") }
  private let since = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 10)
  private func launch(_ path: String = "A", later: Bool = false) -> ModelLoads {
    ModelLoads(cache: compiled, path: path, suite: suite, now: later ? since.addingTimeInterval(5) : since)
  }

  private func clearInstall() {
    UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: root)
  }

  private func bundle(_ name: String, old: Bool, file: String = "data/weights", blocks: Int = 1) throws -> URL {
    let build = try #require(ModelLoads.runningBuild())
    let url = compiled.appending(path: "\(build)/\(name)/\(name).bundle")
    try write(blocks, to: url.appending(path: file))
    if old {
      let date = since.addingTimeInterval(-10)
      try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
      let dates = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
      try #require((dates.creationDate ?? .distantFuture) < since)
      try #require((dates.contentModificationDate ?? .distantFuture) < since)
    }
    return url
  }

  @Test func twinsOnlyMarkThisInstallUntilTheNextFirstLoad() async throws {
    clearInstall()
    defer { clearInstall() }
    let twin = try bundle("AA", old: true), other = try bundle("BB", old: true, blocks: 2)
    let changed = try bundle("CC", old: true, blocks: 4)
    try FileManager.default.setAttributes([.modificationDate: since], ofItemAtPath: changed.path)
    let first = launch()
    await first.loading {}
    let new = try bundle("DD", old: false)
    try FileManager.default.setAttributes([.creationDate: since], ofItemAtPath: new.path)
    let made = try new.resourceValues(forKeys: [.creationDateKey]).creationDate
    try #require(made == since)
    let marked = await first.tidyOnce(store)
    #expect(marked.bytes == 0)
    await first.loading {
      #expect([twin, other, changed, new].allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    let unfinished = try bundle("EE.tmp.12", old: true, blocks: 8)
    let next = launch(later: true)
    await next.loading {
      #expect(FileManager.default.fileExists(atPath: unfinished.path))
      #expect([twin, other, changed, new].map { FileManager.default.fileExists(atPath: $0.path) } == [false, false, true, true])
    }
    #expect(await next.since == since)
    let freed = await next.tidyOnce(store)
    #expect(freed.finished == 2)
    #expect(freed.bytes == 11 * 4096)
    #expect(!FileManager.default.fileExists(atPath: unfinished.path))
    let leftover = try bundle("FF", old: true, blocks: 16)
    await launch(later: true).loading { #expect(FileManager.default.fileExists(atPath: leftover.path)) }
  }

  @Test func changedBundlePathResetsBothDateAndMark() async throws {
    clearInstall()
    defer { clearInstall() }
    let old = try bundle("AA", old: true)
    let first = launch()
    await first.loading {}
    _ = try bundle("BB", old: false)
    _ = await first.tidyOnce(store)
    let updated = launch("B", later: true)
    await updated.loading { #expect(FileManager.default.fileExists(atPath: old.path)) }
    #expect(await updated.since == since.addingTimeInterval(5))
    await launch("B", later: true).loading { #expect(FileManager.default.fileExists(atPath: old.path)) }
  }

  @Test(.serialized, arguments: ["only old", "different name", "different path", "different size", "empty"])
  func noTwinNeverAuthorisesRemoval(_ reason: String) async throws {
    clearInstall()
    defer { clearInstall() }
    let old = try bundle("AA", old: true, blocks: reason == "empty" ? 0 : 1)
    if reason == "only old" { _ = try bundle("CC", old: true) }
    let first = launch()
    await first.loading { #expect(FileManager.default.fileExists(atPath: old.path)) }
    switch reason {
    case "different name": _ = try bundle("BB", old: false, file: "data/other")
    case "different path": _ = try bundle("BB", old: false, file: "other/weights")
    case "different size": _ = try bundle("BB", old: false, blocks: 2)
    case "empty": _ = try bundle("BB", old: false, blocks: 0)
    default: break
    }
    _ = await first.tidyOnce(store)
    await launch(later: true).loading { #expect(FileManager.default.fileExists(atPath: old.path)) }
  }

  @Test func theDevicesStoreKnowsEveryModelInBothFolders() {
    let store = ModelStore.forDevice(.cohereNano, modelsDirectory: shared)

    #expect(store.shared == shared)
    #expect(store.compiled == ModelStore.compiledCopies)
    #expect(store.models == Dictionary(uniqueKeysWithValues: SpeechEngine.Model.allCases.map {
      ($0, [SpeechEngine.modelFolder(for: $0, in: shared), SpeechEngine.modelFolder(for: $0)])
    }))
    #expect(ModelStore.forDevice(.cohereNano).shared == nil)
  }
}
