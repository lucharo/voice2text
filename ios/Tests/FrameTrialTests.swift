import Testing
import UIKit

@MainActor struct FrameTrialTests {
  @Test func openingsTakeTurns() throws {
    let suite = "v2t.tests.frame-trial"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect((0..<4).map { _ in FrameTrial.next(defaults) } == [true, false, true, false])
  }

  @Test func anEditIsTimedToTheUpdateThatDrawsItAndLateUpdatesAreCounted() {
    let trial = FrameTrial(view: UIView(), sooner: false)
    defer { trial.stop() }
    var drawn: [String] = []
    func edit(lift: TimeInterval?) {
      trial.arm(lift: lift) { drawn.append("\($0.fromLift.map { "\(Int($0.rounded()))" } ?? "none") ms, spare \(Int($0.spare.rounded())), \($0.missed) of \($0.updates) late") }
    }
    trial.committed(at: 1.000, deadline: 1.005, shown: 1.016, immediate: false)  // nothing typed yet
    trial.committed(at: 1.030, deadline: 1.020, shown: 1.050, immediate: false)  // late
    edit(lift: 1.030)
    edit(lift: 1.040)  // drawn together with the one before it
    trial.committed(at: 1.050, deadline: 1.054, shown: 1.070, immediate: false)
    edit(lift: nil)
    trial.committed(at: 1.072, deadline: 1.070, shown: 1.090, immediate: false)
    #expect(drawn == ["40 ms, spare 4, 1 of 3 late", "none ms, spare -2, 1 of 1 late"])
  }
}
