import Testing
import UIKit

@MainActor struct DrawnTimerTests {
  @Test func editsDrawnTogetherAreTimedOnceFromTheFirstLiftAndEdit() {
    let timer = DrawnTimer(view: UIView())
    defer { timer.stop() }
    var drawn: [DrawnTimer.Drawn] = []
    timer.arm(lift: 0, edited: 0.015625) { drawn.append($0) }
    timer.arm(lift: 0.02, edited: 0.03) { drawn.append($0) }
    timer.committed(at: 0.03125, deadline: 0.0390625, shown: 0.046875)
    timer.committed(at: 0.05, deadline: 0.055, shown: 0.06)
    #expect(drawn == [.init(fromLift: 46.875, fromEdit: 31.25, spare: 7.8125, updates: 1, missed: 0)])
  }

  @Test func updatesAndMissedDeadlinesCountSinceTheLastReport() {
    let timer = DrawnTimer(view: UIView())
    defer { timer.stop() }
    var drawn: [DrawnTimer.Drawn] = []
    timer.committed(at: 0.01, deadline: 0.009, shown: 0.02)
    timer.arm(lift: nil, edited: 0.03125) { drawn.append($0) }
    timer.committed(at: 0.04, deadline: 0.04, shown: 0.0625)
    timer.arm(lift: nil, edited: 0.0625) { drawn.append($0) }
    timer.committed(at: 0.078125, deadline: 0.0703125, shown: 0.09375)
    #expect(drawn == [.init(fromLift: nil, fromEdit: 31.25, spare: 0, updates: 2, missed: 1),
                      .init(fromLift: nil, fromEdit: 31.25, spare: -7.8125, updates: 1, missed: 1)])
  }
}
