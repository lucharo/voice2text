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

  @Test func finishedCopiesSurviveEvenBesideAnUnfinishedOne() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try fill()
    let intact = compiled.appending(path: "26A1/AB/CD.bundle")
    let sibling = compiled.appending(path: "26A1/EF/01.bundle")
    let unfinished = compiled.appending(path: "26A1/EF/01.tmp.123_456.bundle")
    try write(4, to: sibling.appending(path: "weights.bin"))
    try write(2, to: unfinished.appending(path: "weights.bin"))
    let before = store.bytes

    let freed = store.tidyCompiledCopies(before: .distantFuture, runningBuild: "26A1")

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

    let freed = store.tidyCompiledCopies(before: cutoff, runningBuild: "26B2a")

    #expect(freed == 8 * 4096)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(store.bytes == 7 * 4096)
    #expect(store.tidyCompiledCopies(before: .distantPast, runningBuild: "26B2a") == 0)
  }

  @Test func noRecognisedRunningBuildLeavesEvenUnfinishedCopiesAlone() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try write(1, to: compiled.appending(path: "26A1/AB/01.tmp.123_456.bundle/weights.bin"))
    try write(2, to: compiled.appending(path: "unknown/AB/01.tmp.123_456.bundle/weights.bin"))

    for build: String? in [nil, "", "unknown", "26B2"] {
      #expect(store.tidyCompiledCopies(before: .distantFuture, runningBuild: build) == 0)
      #expect(store.bytes == 3 * 4096)
    }
  }

  @Test func tidyWaitsForALoadAndDoesNotRunAgainInThatProcess() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let build = try #require(ModelLoads.runningBuild())
    let current = compiled.appending(path: "\(build)/AB/CD.bundle/weights.bin")
    let old = compiled.appending(path: build == "26A1" ? "26B2" : "26A1").appending(path: "EF/01.bundle/weights.bin")
    try write(1, to: current)
    try write(2, to: old)
    let loads = ModelLoads(), store = store

    let tidy = await loads.loading {
      let task = Task { await loads.tidyOnce(store) }
      let deadline = Date().addingTimeInterval(5)
      while !(await loads.scheduled), Date() < deadline { await Task.yield() }
      #expect(await loads.scheduled)
      #expect(FileManager.default.fileExists(atPath: old.path))
      return task
    }
    #expect(await tidy.value == 2 * 4096)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    try write(2, to: old)
    #expect(await loads.tidyOnce(store) == 0)
    #expect(store.bytes == 3 * 4096)
  }

  @Test func manualDeleteWaitsForLoadsAndUnloadsCleanupBeforeRemovingCopies() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try fill()
    let loads = ModelLoads(), store = store, cache = compiled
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

    #expect(store.tidyCompiledCopies(before: .distantFuture, runningBuild: "26B2") == 0)
    #expect(ModelStore.bytes(in: shared) == 4096)
    #expect(try fm.destinationOfSymbolicLink(atPath: compiled.appending(path: "26A1").path) == shared.path)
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
