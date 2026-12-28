import Foundation
import Testing

@testable import V2TCommands
@testable import V2TStore

private let appName = "Voice2Text.app"

/// GitHub, with one release: what it was asked for, and its answer.
private actor GitHub {
  var tag = "v1.3.0", app = "ours 1.3.0", isDown = false
  private(set) var asked: [String] = []

  func change(_ work: @Sendable (isolated GitHub) -> Void) { work(self) }
  func fetch(_ from: URL, _ to: URL) throws {
    asked.append(from.absoluteString)
    if isDown { throw Updates.Problem(description: "offline") }
    try Data((from == Updates.latest ? "{\"tag_name\": \"\(tag)\"}" : app).utf8).write(to: to)
  }
}

extension Desk {
  /// A Mac whose tools write down what they are asked. An app is a folder with a file `signed`, which says who made it.
  fileprivate static func mac(_ github: GitHub, app: String? = "Applications", by: String = "ours 1.2.3") throws -> Desk {
    let desk = try Desk()
    desk.download = { try await github.fetch($0, $1) }
    if let app { try desk.putApp("\(app)/\(appName)", by: by) }
    try desk.putTool("mac/codesign", #"for app; do :; done; echo "$5" >> "$0.log"; grep -q ours "$app/signed" || { echo not ours >&2; exit 1; }"#)
    try desk.putTool("mac/v2t", #"[ "$*" = --version ] && echo v2t 1.3.0"#)
    try desk.putTool("mac/ditto", #"""
      [ "$1" = -x ] || exec cp -R "$1" "$2"
      app="$4/Voice2Text.app"
      mkdir -p "$app/Contents/MacOS" && cp "$3" "$app/signed" && cp "${0%/*}/v2t" "$app/Contents/MacOS/v2t"
      """#)
    try desk.putTool("mac/open", #"echo "$1" >> "$0.log""#)
    return desk
  }
  fileprivate func putApp(_ name: String, by: String) throws { try write(Data(by.utf8), to: "\(name)/signed") }
  fileprivate func files(in name: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: self[name].path)) ?? []).sorted() }
  fileprivate func update(_ args: String...) async throws -> [String: JSONValue] {
    let said = try await finish(["update", "--json"] + args)
    guard said.status == 0, case .object(let answer)? = JSONValue(json: said.out) else { throw Broken(description: "\(said)") }
    return answer
  }
}

@Test func asksGitHubOnceADay() async throws {
  let github = GitHub(), desk = try Desk.mac(github), updates = Updates(console: desk.console()), day = 86_400.0, first = 1000.5
  #expect(try await updates.release(at: first) == ["latest": "1.3.0", "checked_at": .real(first)])
  await github.change { $0.tag = "v1.4.0" }
  #expect(try await updates.release(at: first + day - 1)["latest"] == "1.3.0")
  #expect(await github.asked == [Updates.latest.absoluteString])
  await github.change { $0.isDown = true }
  let failed = first + day
  for later in [0.0, 3599] {
    let answer = try await updates.release(at: failed + later)
    #expect(answer == ["latest": "1.3.0", "checked_at": .real(first), "failed_at": .real(failed), "error": "offline"])
  }
  #expect(await github.asked.count == 2)
  await github.change { $0.isDown = false }
  #expect(try await updates.release(at: failed + 3600) == ["latest": "1.4.0", "checked_at": .real(failed + 3600)])
  #expect(desk.files(in: ".v2t/run/staged-app") == [])
}

@Test(arguments: ["1.4.0", "v1.4.0-rc.1", "v", "v1..2"]) func aTagThatIsNoReleaseIsNoUpdate(tag: String) async throws {
  let github = GitHub(), desk = try Desk.mac(github)
  await github.change { $0.tag = tag }
  let answer = try await desk.update()
  #expect(answer["update"] == false && answer["latest"] == .null && answer["error"] == "GitHub's answer names no release")
}

@Test func twoWhoAskAtOnceAskGitHubOnce() async throws {
  let github = GitHub(), desk = try Desk.mac(github), updates = Updates(console: desk.console())
  async let one = updates.release(), other = updates.release()
  #expect(try await one == other)
  #expect(await github.asked.count == 1)
}

@Test func theAppWeSignedReplacesItself() async throws {
  let github = GitHub(), desk = try Desk.mac(github), answer = try await desk.update()
  let v2t = "{home}/Applications/\(appName)/Contents/Resources/v2t", app = "{home}/Applications/\(appName)"
  guard case .list(let relaunch)? = answer["relaunch"], relaunch.count == 7 else { throw Broken(description: "\(answer)") }
  #expect(relaunch[0] == "/bin/sh" && relaunch[4...] == [.text(v2t), "1.3.0", .text(app)])
  var rest = answer
  (rest["relaunch"], rest["checked_at"]) = (nil, nil)
  #expect(
    rest == [
      "engine_version": "1.2.3", "app_version": "1.2.3", "latest": "1.3.0", "error": .null, "app_route": "direct", "update": true,
      "commands": .list([.list([.text(v2t), "update", "--stage-app", "1.3.0"])]), "restart": "app",
    ])
  let requirement = try #require(desk.text("mac/codesign.log"))
  #expect(requirement.contains(#"leaf[subject.OU] = "7V3HZUL435""#) && requirement.contains(#"identifier "com.lucharo.voice2text""#))
  #expect(try await desk.update("--app-version", "1.3.0")["update"] == false, "the app has it already")
  #expect(try await desk.update("--app-version", "1.10.0")["update"] == false, "the app is newer than the release")
}

@Test func homebrewUpdatesTheAppItInstalled() async throws {
  let desk = try Desk.mac(GitHub())
  try desk.write(Data(), to: "Caskroom/1.2.3")
  let without = try await desk.update()
  #expect(without["app_route"] == "cask" && without["update"] == false && without["latest"] == "1.3.0", "no brew to ask")
  try desk.putTool("bin/brew", "exit 1")
  let answer = try await desk.update()
  #expect(answer["update"] == true && answer["commands"] == .list([.list(["{home}/bin/brew", "upgrade", "--cask", "voice2text"])]))
  #expect(answer["relaunch"] == .list(["/usr/bin/open", .text("{home}/Applications/\(appName)")]))
}

@Test func leavesAnyOtherAppAlone() async throws {
  func route(_ desk: Desk, _ app: String) async throws -> [JSONValue?] {
    let answer = try await desk.update("--app", "{home}/\(app)/\(appName)")
    return [answer["app_route"], answer["update"], answer["commands"], answer["relaunch"]]
  }
  let other: [JSONValue?] = ["other", false, .list([]), .list([])]
  let unsigned = try Desk.mac(GitHub(), by: "someone else")
  #expect(try await route(unsigned, "Applications") == other)
  let desk = try Desk.mac(GitHub())
  for folder in ["build", "My Applications"] {
    try desk.putApp("\(folder)/\(appName)", by: "ours")
    #expect(try await route(desk, folder) == other, "not the one that opens")
  }
  let alone = try Desk.mac(GitHub(), app: "My Applications")
  try alone.write(Data(), to: "Caskroom/1.2.3")
  #expect(try await route(alone, "My Applications")[0] == "direct", "Homebrew's own copy is gone")
  let plain = try await alone.finish(["update"])
  #expect(plain.out.contains("v2t 1.3.0 is out (you have 1.2.3): get it the way you got this one"))
}

@Test func saysInWordsWhetherThereIsOne() async throws {
  let github = GitHub(), desk = try Desk.mac(github)
  #expect(try await desk.finish(["update"]).out.contains("v2t 1.3.0 is out (you have 1.2.3): update it from the menu of Voice2Text"))
  #expect(try await desk.finish(["update", "--app-version", "1.10.0"]).out == "v2t is up to date (1.10.0)\n")
  let unnumbered = try await desk.finish(["update", "--app-version", "dev"])
  #expect(unnumbered.status == 1 && unnumbered.err == "v2t dev has no release number to compare with the latest, 1.3.0\n")
  await github.change { $0.isDown = true }
  let offline = try await Desk.mac(github).finish(["update"])
  #expect(offline.status == 1 && offline.err == "v2t 1.2.3; GitHub could not be asked for the latest: offline\n")
}

@Test func downloadsAReleaseAndPutsItInPlace() async throws {
  let github = GitHub(), desk = try Desk.mac(github), app = "Applications/\(appName)"
  let staged = "Voice2Text-1.3.0.app"
  try desk.write(Data("ours, half".utf8), to: ".v2t/run/staged-app/\(staged)/signed")
  let said = try await desk.finish(["update", "--stage-app", "1.3.0"])
  #expect(said.status == 0 && said.out == "{home}/.v2t/run/staged-app/\(staged)\n")
  #expect(await github.asked == ["https://github.com/lucharo/voice2text/releases/download/v1.3.0/Voice2Text-1.3.0.zip"])
  #expect(desk.files(in: ".v2t/run/staged-app") == [staged] && desk.text(".v2t/run/staged-app/\(staged)/signed") == "ours 1.3.0")
  #expect(desk.text("\(app)/signed") == "ours 1.2.3", "the app goes on")

  let swapped = try await desk.finish(["update", "--swap-app", "1.3.0", "--bundle", "{home}/\(app)"])
  #expect(swapped.status == 0 && swapped.out == "{home}/\(app)\n")
  #expect(desk.text("\(app)/signed") == "ours 1.3.0" && desk.files(in: "Applications") == [appName])
  #expect(desk.files(in: ".v2t/run/staged-app") == [] && desk.text("mac/open.log") == desk[app].path + "\n")
}

@Test func anEngineThatNeverAnswersDoesNotReplaceTheApp() async throws {
  let desk = try Desk.mac(GitHub()), app = "Applications/\(appName)"
  try desk.putTool("mac/v2t", "echo $$ > '\(desk["pid"].path)'; exec /bin/sleep 60")
  let result = try await desk.finish(["update", "--stage-app", "1.3.0"])
  #expect(result.status == 1 && result.err.contains("ask IT"))
  #expect(desk.files(in: ".v2t/run/staged-app") == [])
  #expect(desk.text("\(app)/signed") == "ours 1.2.3")
  let pid = try #require(desk.text("pid").flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
  #expect(kill(pid, 0) == -1 && errno == ESRCH)
}

@Test func aStagedEngineMustStillAnswerBeforeTheSwap() async throws {
  let desk = try Desk.mac(GitHub()), app = "Applications/\(appName)"
  _ = try await desk.finish(["update", "--stage-app", "1.3.0"])
  try desk.putTool(".v2t/run/staged-app/Voice2Text-1.3.0.app/Contents/MacOS/v2t", "exit 0")
  let result = try await desk.finish(["update", "--swap-app", "1.3.0", "--bundle", "{home}/\(app)"])
  #expect(result.status == 1 && result.err.contains("ask IT"))
  #expect(desk.text("\(app)/signed") == "ours 1.2.3" && desk.files(in: "Applications") == [appName])
  #expect(desk.text("mac/open.log") == nil)
}

@Test func anAppThatIsNotOursNeverComesInItsPlace() async throws {
  let github = GitHub(), desk = try Desk.mac(github), app = "Applications/\(appName)"
  await github.change { $0.app = "someone else" }
  let swap = ["update", "--swap-app", "1.3.0", "--bundle", "{home}/\(app)"]
  let refused = try await desk.finish(["update", "--stage-app", "1.3.0"])
  #expect(refused.status == 1 && refused.err == "could not update v2t: codesign failed: not ours\n")
  #expect(desk.files(in: ".v2t/run/staged-app") == [])
  #expect(try await desk.finish(swap).err.contains("there is no"))
  try desk.write(Data("someone else".utf8), to: ".v2t/run/staged-app/Voice2Text-1.3.0.app/signed")
  #expect(try await desk.finish(swap).status == 1)
  #expect(desk.text("\(app)/signed") == "ours 1.2.3" && desk.files(in: "Applications") == [appName] && desk.text("mac/open.log") == nil)
}

@Test func aSwapThatFailsLeavesTheAppThatWasThere() async throws {
  let desk = try Desk.mac(GitHub()), app = "Applications/\(appName)"
  _ = try await desk.finish(["update", "--stage-app", "1.3.0"])
  let elsewhere = try await desk.finish(["update", "--swap-app", "1.3.0", "--bundle", "{home}/Applications"])
  #expect(elsewhere.status == 1 && elsewhere.err.contains("is not \(appName)"))
  try desk.putTool("mac/ditto", #"cp -R "$1" "$2"; echo disk full >&2; exit 1"#)
  let full = try await desk.finish(["update", "--swap-app", "1.3.0", "--bundle", "{home}/\(app)"])
  #expect(full.status == 1 && full.err == "could not update v2t: ditto failed: disk full\n")
  #expect(desk.text("\(app)/signed") == "ours 1.2.3" && desk.files(in: "Applications") == [appName])
  // the copy vanishes before it is moved into place: the old app is put back
  try desk.putTool("mac/ditto", "exit 0")
  #expect(try await desk.finish(["update", "--swap-app", "1.3.0", "--bundle", "{home}/\(app)"]).status == 1)
  #expect(desk.text("\(app)/signed") == "ours 1.2.3" && desk.files(in: "Applications") == [appName])
}
