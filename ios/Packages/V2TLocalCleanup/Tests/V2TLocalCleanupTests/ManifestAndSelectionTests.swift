import Foundation
import Testing
import V2TCleanup
@testable import V2TLocalCleanup

/// The model's manifest, which cleanup runs, and the prompt and token budget the phone measured (#343).
struct ManifestTests {
  let m = LocalCleanupModel.qwen25

  @Test func listsEveryFileTheCleanerLoadsInLoadOrder() {
    #expect(m.files == [
      "qwen25_embeddings.mlmodelc",
      "qwen25_FFN_PF_lut6_chunk_01of02.mlmodelc", "qwen25_FFN_PF_lut6_chunk_02of02.mlmodelc",
      "qwen25_lm_head_lut6.mlmodelc",
      "tokenizer.json", "tokenizer_config.json", "config.json",
    ])
  }

  /// A `v*` tag starts the Mac release workflow and an `ios-v*` tag the App Store one; the model's tag must be
  /// neither, and its archive is the file make_archive.sh writes.
  @Test func downloadsFromAReleaseTagNoWorkflowWatches() {
    let parts = m.url.pathComponents
    #expect(m.url.host == "github.com")
    #expect(Array(parts.prefix(5)) == ["/", "lucharo", "voice2text", "releases", "download"])
    let tag = parts[5]
    #expect(tag == "models-qwen25-cleanup-1")
    #expect(!tag.hasPrefix("v") && !tag.hasPrefix("ios-v"))
    #expect(m.archiveName == "\(m.folder).aar")
  }

  @Test func checksumIsLowercaseSHA256Hex() {
    #expect(m.sha256.count == 64)
    #expect(m.sha256.allSatisfy { "0123456789abcdef".contains($0) })
  }

  @Test func downloadSizeInWholeMegabytes() {
    #expect(m.downloadMB == 584)
  }

  @Test func withURLKeepsEverythingElse() {
    let local = URL(fileURLWithPath: "/tmp/model.aar")
    let moved = m.with(url: local)
    #expect(moved.url == local)
    #expect(moved.with(url: m.url) == m)
  }
}

struct SelectionTests {
  /// Every combination of the three inputs: the downloaded model only once it is on the device, then when picked
  /// or when there is no Apple Intelligence; Apple's model otherwise; no cleanup when neither can run.
  @Test func effectiveCleanupForEveryCombination() {
    var table: [String: CleanupEngine] = [:]
    for picked in [false, true] {
      for apple in [false, true] {
        for ready in [false, true] {
          table["picked \(picked), apple \(apple), ready \(ready)"] =
            CleanupEngine.effective(localPicked: picked, appleIntelligence: apple, localReady: ready)
        }
      }
    }
    #expect(table == [
      "picked false, apple false, ready false": .none,
      "picked false, apple false, ready true": .localModel,
      "picked false, apple true, ready false": .appleIntelligence,
      "picked false, apple true, ready true": .appleIntelligence,
      "picked true, apple false, ready false": .none,
      "picked true, apple false, ready true": .localModel,
      "picked true, apple true, ready false": .appleIntelligence,
      "picked true, apple true, ready true": .localModel,
    ])
  }
}

struct PromptBudgetTests {
  @Test func casualPromptIsTheRulesAndFirstThreeExamplesThenTheChunk() {
    let messages = LocalCleanupPrompt.messages(for: "um so we ship it", mode: .casual)
    var expected = [ChatMessage(role: "system", content: CleanupPrompt.system(.casual))]
    for (raw, clean) in CleanupPrompt.examples(.casual).prefix(3) {
      expected += [ChatMessage(role: "user", content: raw), ChatMessage(role: "assistant", content: clean)]
    }
    expected.append(ChatMessage(role: "user", content: "um so we ship it"))
    #expect(messages == expected)
  }

  /// No dictionary terms: they do not fit the 768-token context with a chunk and its answer.
  @Test func promptCarriesNoDictionary() {
    #expect(LocalCleanupPrompt.messages(for: "x", mode: .casual)[0].content == CleanupPrompt.system(.casual))
  }

  @Test func strictUsesItsOwnRulesAndExamples() {
    let messages = LocalCleanupPrompt.messages(for: "x", mode: .strict)
    #expect(messages[0].content == CleanupPrompt.system(.strict))
    #expect(messages[1].content == CleanupPrompt.examples(.strict)[0].raw)
    #expect(messages.count == 8)
  }

  @Test func capIsThreeTokensPerWordAndAtLeast64() {
    #expect(LocalCleanupPrompt.tokenCap(words: 5, promptTokens: 490, context: 768) == 64)
    #expect(LocalCleanupPrompt.tokenCap(words: 22, promptTokens: 490, context: 768) == 66)
  }

  /// The measured prompt (483 tokens) with a full 60-word chunk (about 80 tokens) leaves room for the whole cap.
  @Test func aFullChunkAfterTheMeasuredPromptGetsItsWholeCap() {
    #expect(LocalCleanupPrompt.tokenCap(words: 60, promptTokens: 483 + 80, context: 768) == 180)
  }

  @Test func capNeverRunsPastTheContext() {
    #expect(LocalCleanupPrompt.tokenCap(words: 60, promptTokens: 700, context: 768) == 68)
    #expect(LocalCleanupPrompt.tokenCap(words: 60, promptTokens: 766, context: 768) == 2)
  }

  @Test func aPromptThatFillsTheContextGetsNoCap() {
    #expect(LocalCleanupPrompt.tokenCap(words: 60, promptTokens: 767, context: 768) == nil)
    #expect(LocalCleanupPrompt.tokenCap(words: 60, promptTokens: 900, context: 768) == nil)
  }

  @Test func chunksAreSixtyWords() {
    #expect(LocalCleanupPrompt.chunkWords == 60)
  }
}
