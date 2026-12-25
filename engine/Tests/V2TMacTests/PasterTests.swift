import AppKit
import Testing

@testable import V2TMac

/// What the app in front sees when Cmd+V arrives, and who is in front.
private final class Screen: @unchecked Sendable {
  private let lock = NSLock()
  private var texts: [String?] = [], kinds: [[NSPasteboard.PasteboardType]] = [], app: pid_t = 1

  var pasted: [String?] { lock.withLock { texts } }
  var front: pid_t {
    get { lock.withLock { app } }
    set { lock.withLock { app = newValue } }
  }
  var types: [[NSPasteboard.PasteboardType]] { lock.withLock { kinds } }
  func paste(_ clipboard: NSPasteboard) {
    lock.withLock {
      texts.append(clipboard.string(forType: .string))
      kinds.append(clipboard.types ?? [])
    }
  }
}

@Suite(.serialized) struct PasterTests {
  // a clipboard of the tests' own, never the user's
  private let clipboard = NSPasteboard(name: NSPasteboard.Name("ai.v2t.tests")), screen = Screen()
  private let lock = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-\(UUID().uuidString)/run/clipboard.lock")
  private let sketch = NSPasteboard.PasteboardType("ai.v2t.tests.sketch")

  private func paster(restoreAfter: Double) -> Paster {
    Paster(
      clipboard, lock: lock, restoreAfter: restoreAfter, front: { [screen] in screen.front },
      press: { [screen] in screen.paste(NSPasteboard(name: NSPasteboard.Name("ai.v2t.tests"))) })
  }
  private func copy(_ text: String) {
    let one = NSPasteboardItem(), two = NSPasteboardItem()
    one.setString(text, forType: .string)
    one.setData(Data([1, 2, 3]), forType: sketch)
    two.setString("and more", forType: .string)
    clipboard.clearContents()
    clipboard.writeObjects([one, two])
  }
  private func holdsWhatWasCopied(_ text: String) -> Bool {
    let items = clipboard.pasteboardItems ?? []
    return items.map { $0.string(forType: .string) } == [text, "and more"] && items[0].data(forType: sketch) == Data([1, 2, 3])
  }

  @Test func pastesAndBringsTheWholeClipboardBack() async throws {
    let paster = paster(restoreAfter: 0.3)
    copy("mine")
    try await paster.paste("dictated") { true }
    try await paster.paste("again") { true }
    #expect(screen.pasted == ["dictated", "again"])
    paster.settle()
    #expect(holdsWhatWasCopied("mine"))
    let change = clipboard.changeCount
    paster.settle()
    #expect(clipboard.changeCount == change, "once")
  }

  @Test func leavesTheTextThereForAnAppSlowToTakeIt() async throws {
    copy("mine")
    try await paster(restoreAfter: 60).paste("dictated") { true }  // longer than any Mac takes to get to the next line
    #expect(clipboard.string(forType: .string) == "dictated")
  }

  @Test func clipboardManagersDoNotKeepADictation() async throws {
    let marked = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    let paster = paster(restoreAfter: 0.05)
    copy("mine")
    try await paster.paste("dictated") { true }
    paster.settle()
    #expect(screen.types.map(\.first) == [marked], "before the text, so that is never there without it")
    #expect(holdsWhatWasCopied("mine") && clipboard.types?.contains(marked) == false)
  }

  @Test func bringsItBackByItself() async throws {
    let paster = paster(restoreAfter: 0.05)
    copy("mine")
    try await paster.paste("dictated") { true }
    // its lock says when it is done: AppKit throws where one thread reads a clipboard while another writes it
    let lease = open(lock.path, O_RDWR | O_CLOEXEC), end = Date() + 10
    defer { close(lease) }
    while flock(lease, LOCK_EX | LOCK_NB) != 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
    #expect(holdsWhatWasCopied("mine"))
  }

  @Test func leavesWhatWasCopiedSince() async throws {
    let paster = paster(restoreAfter: 0.5)  // not while "newer" is being copied
    copy("mine")
    try await paster.paste("dictated") { true }
    copy("newer")
    paster.settle()
    #expect(holdsWhatWasCopied("newer"))
  }

  @Test func touchesNothingWhenItIsNoLongerWanted() async throws {
    copy("mine")
    let change = clipboard.changeCount
    try await paster(restoreAfter: 0.05).paste("dictated") { false }
    #expect(screen.pasted == [] && clipboard.changeCount == change)
  }

  @Test(arguments: [1, 2]) func waitsForTheMenusPasteUnlessTheAppChangesMeanwhile(next: pid_t) async throws {
    try FileManager.default.createDirectory(at: lock.deletingLastPathComponent(), withIntermediateDirectories: true)
    let menu = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(flock(menu, LOCK_EX | LOCK_NB) == 0)
    copy("mine")
    let paster = paster(restoreAfter: 0.05), screen = screen
    async let paste: Void = paster.paste("dictated") {
      #expect(screen.front == 1, "the app the words were for")
      return true
    }
    try await Task.sleep(for: .milliseconds(200))
    #expect(screen.pasted == [])
    screen.front = next
    close(menu)
    if next == 1 {
      try await paste
      #expect(screen.pasted == ["dictated"])
    } else {
      do {
        try await paste
        Issue.record("pasted into another app")
      } catch { #expect("\(error)".contains("destination app changed")) }
      #expect(screen.pasted == [])
    }
    paster.settle()
    #expect(holdsWhatWasCopied("mine"))
  }

  @Test func givesUpWhereTheMenuNeverLetsGo() async throws {
    try FileManager.default.createDirectory(at: lock.deletingLastPathComponent(), withIntermediateDirectories: true)
    let menu = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(flock(menu, LOCK_EX | LOCK_NB) == 0)
    defer { close(menu) }
    copy("mine")
    await #expect(throws: Paster.Failure.self) { try await paster(restoreAfter: 0).paste("dictated") { true } }
    #expect(screen.pasted == [] && holdsWhatWasCopied("mine"))
  }

  @Test func itsCommandVIsMarkedAsItsOwn() {
    let keys = Paster.commandV
    #expect(keys.map(\.type) == [.keyDown, .keyUp])
    for key in keys {
      #expect(key.getIntegerValueField(.keyboardEventKeycode) == 9 && key.flags.contains(.maskCommand))
      #expect(key.getIntegerValueField(.eventSourceUserData) == KeyListener.ownKeys)
    }
  }
}

@Suite struct MusicTests {
  /// A player that writes down what it is told, and `plays` or not.
  private func withPlayer(plays: Bool, _ body: (Music, () -> [String]) -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let player = folder.appendingPathComponent("player"), log = folder.appendingPathComponent("log")
    let script = "#!/bin/sh\n[ $1 = get ] && echo \(plays ? 1 : 0) || echo $1 >> '\(log.path)'\n"
    try script.write(to: player, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: player.path)
    #expect(MacDesktop.find("player", path: "/nowhere:\(folder.path)") == player.path)
    let music = Music(player: player.path)
    body(music) {
      music.wait()
      return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
  }

  @Test func playsOnOnlyWhatItPaused() throws {
    try withPlayer(plays: true) { music, told in
      music.pause()
      #expect(told() == ["pause"])
      music.resume()
      music.resume()
      #expect(told() == ["pause", "play"])
    }
    try withPlayer(plays: false) { music, told in
      music.pause()
      music.resume()
      #expect(told() == [])
    }
    #expect(MacDesktop.find("no-such-player", path: nil) == nil)
  }
}
