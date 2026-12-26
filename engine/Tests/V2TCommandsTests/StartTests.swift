import ArgumentParser
import Foundation
import Testing
import V2TStore

@Test(arguments: [[], ["run"], ["run", "--config", "{home}/work.toml"]])
func aStartWithoutOverridesCanReadChangedSettings(_ args: [String]) async throws {
  let desk = try Desk(["work.toml": "[cleanup]\nmode = \"strict\"\n"])
  let said = try await desk.finish(args)
  let launch = try #require(desk.launch)
  #expect(said.status == 0 && launch.fixed == nil)
  #expect(launch.folder.config == (args.count > 1 ? desk["work.toml"] : desk.store.config))
}

@Test(arguments: [["run", "--backend"], ["--model"]])
func startFlagsCoverTheFileForOneRun(_ prefix: [String]) async throws {
  let original = "[audio]\ndevice = \"Desk mic\"\n[cleanup]\nengine = \"apple\"\n"
  let desk = try Desk(["work.toml": original])
  let said = try await desk.finish(prefix + ["bark-3.0-pro", "--config", "{home}/work.toml", "--cleanup-engine", "mlx",
    "--cleanup-model", "Qwen3.5-2B", "--strict", "--pause-music"])
  let launch = try #require(desk.launch), settings = try #require(launch.fixed)
  #expect(said.status == 0 && launch.folder.config == desk["work.toml"])
  #expect(settings.microphone == "Desk mic" && settings.offeredSpeech.model == .bark)
  #expect(settings.offeredCleanup.model == .qwenMiddle && settings.mode == "strict" && settings.pauseMusic)
  #expect(desk.text("work.toml") == original && desk.text(".v2t/config.toml") == nil)
}

@Test func aRawStartOverridesCleanupWithoutChangingTheFile() async throws {
  let desk = try Desk([".v2t/config.toml": "[cleanup]\nmode = \"strict\"\n"])
  _ = try await desk.finish(["--no-cleanup", "--casual"])
  let settings = try #require(desk.launch?.fixed)
  #expect(!settings.cleanupEnabled && settings.mode == "casual")
  #expect(try Settings.read(in: desk.store).mode == "strict")
}

@Test(arguments: [["--model", "parakeet-v3-coreml"], ["--cleanup-model", "Qwen3.5-4B"], ["--cleanup-engine", "ollama"]])
func aWrongStartChoiceListsTheChoices(_ choice: [String]) async throws {
  let desk = try Desk()
  do {
    _ = try await desk.finish(["run", choice[0], "unknown"])
    Issue.record("accepted an unknown model")
  } catch let error as ValidationError {
    #expect(error.message.contains(choice[1]))
  }
  #expect(desk.launch == nil)
}

@Test func setupKeepsTheFileUnlessAskedToChangeIt() throws {
  let desk = try Desk([".v2t/config.toml": "# mine\n"])
  let said = try desk.run(["setup"], given: "\n")
  #expect(said.status == 0 && said.out.contains("Overwrite?") && desk.text(".v2t/config.toml") == "# mine\n")
}

@Test func setupCanPickBarkAndTurnOffCleanup() throws {
  let desk = try Desk([".v2t/config.toml": "[audio]\ndevice = \"Desk mic\"\n"])
  let said = try desk.run(["setup"], given: "yes\n4\nn\n")
  let settings = try Settings.read(in: desk.store)
  #expect(said.status == 0 && said.out.contains("4) Bark 3.0 Pro"))
  #expect(settings.offeredSpeech.model == .bark && !settings.cleanupEnabled && settings.microphone == "Desk mic")
}

@Test func setupOffersOllamaOnlyWhenInstalled() throws {
  let desk = try Desk()
  try desk.putTool("bin/ollama", "exit 1")
  let said = try desk.run(["setup"], given: "2\ny\n2\n")
  let settings = try Settings.read(in: desk.store)
  #expect(said.status == 0 && said.out.contains("ollama pull qwen3:4b-instruct-2507-q4_K_M"))
  #expect(settings.offeredSpeech.model == .qwen && settings.cleanupEngine == "ollama" && settings.cleanupEnabled)
}

@Test func setupDefaultsToLocalCleanup() throws {
  let desk = try Desk()
  let said = try desk.run(["setup"], given: "\n\n")
  #expect(said.status == 0 && said.out.contains("wrote ") && !said.out.contains("2) Ollama"))
  #expect(try Settings.read(in: desk.store) == Settings())
}

@Test(arguments: ["", "3\n"]) func setupNeedsAnswers(_ input: String) throws {
  let desk = try Desk()
  let said = try desk.run(["setup"], given: input)
  #expect(said.status == 1 && said.err.contains("v2t config --init") && said.err.split(separator: "\n").count == 1)
  #expect(desk.text(".v2t/config.toml") == nil)
}

private let app = "My Applications/Voice2Text.app"

extension Desk {
  fileprivate func putApp(version: String) throws {
    let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version], format: .xml, options: 0)
    try write(info, to: "\(app)/Contents/Info.plist")
  }
}

@Test(arguments: [["menubar"], ["menubar", "install"], ["menubar", "open"]])
func opensTheInstalledApp(_ args: [String]) throws {
  let desk = try Desk()
  try desk.putTool("\(app)/Contents/MacOS/Voice2Text", "exit 1")
  try desk.putTool("mac/open", "printf '%s\\n' \"$@\" > '\(desk["opened"].path)'")
  let said = try desk.run(args)
  #expect(said.status == 0 && desk.text("opened") == desk[app].path + "\n")
}

@Test(arguments: [["menubar"], ["service", "status"]]) func aMissingAppHasAnInstallLine(_ args: [String]) throws {
  let desk = try Desk()
  let said = try desk.run(args)
  #expect(said.status == 1 && said.err.contains("curl -fsSL https://v2t.luischav.es/install.sh | sh"))
}

@Test func buildingPointsToTheBuildScript() throws {
  let desk = try Desk()
  let said = try desk.run(["menubar", "build"])
  #expect(said.status == 1 && said.err.contains("scripts/build_app.py"))
}

@Test(arguments: ["install", "start", "stop", "status", "uninstall"]) func theAppHandlesServiceRequests(_ action: String) throws {
  let desk = try Desk()
  try desk.putApp(version: "1.2.3")
  try desk.putTool("\(app)/Contents/MacOS/Voice2Text", "printf '%s\\n' \"$@\"")
  let said = try desk.run(["service", action])
  #expect(said.status == 0 && said.out == "--service\n\(action)\n")
}

@Test func anOlderAppDoesNotUnderstandServiceRequests() throws {
  let desk = try Desk()
  try desk.putApp(version: "1.2.2")
  try desk.putTool("\(app)/Contents/MacOS/v2t", "exit 0")  // as 0.9.1 has
  try desk.putTool("\(app)/Contents/MacOS/Voice2Text", "exit 0")
  let said = try desk.run(["service", "start"])
  #expect(said.status == 1 && said.err.contains("Update Voice2Text"))
}

@Test func serviceReportsAnApprovalRequestAsAFailure() throws {
  let desk = try Desk()
  try desk.putApp(version: "1.2.3")
  try desk.putTool("\(app)/Contents/MacOS/Voice2Text", "echo 'Approve in System Settings' >&2; exit 1")
  let said = try desk.run(["service", "install"])
  #expect(said.status == 1 && said.err.contains("Approve in System Settings"))
}
