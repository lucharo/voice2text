import CoreGraphics
print("macOS counted", CGEventSource.counterForEventType(.hidSystemState, eventType: .flagsChanged), "modifier changes, Command", CGEventSource.flagsState(.hidSystemState).contains(.maskCommand) ? "held" : "up")
