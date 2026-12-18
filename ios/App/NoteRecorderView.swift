import SwiftUI

/// The whole screen while a note records and saves, over whichever tab v2t was on (#363): the time, the sound as it
/// comes in, and one way to stop. It closes on the list, with the note in it.
struct NoteRecorderView: View {
  @Environment(NoteCapture.self) private var capture
  @State private var cancelling = false
  /// Saving is taking long (the speech model is still loading, say): the rest of v2t is offered meanwhile.
  @State private var slow = false
  @ScaledMetric(relativeTo: .largeTitle) private var clockSize = 76

  private var take: NoteCapture.Take? { capture.take }
  private var recording: Bool { take?.length == nil }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        Spacer()
        clock
        Text(recording ? "Recording" : "Saving…").font(.title3).foregroundStyle(.secondary)
          .contentTransition(.opacity).padding(.top, 4)
        ZStack {
          if recording {
            LiveWave(levels: capture.levels, newest: capture.newestLevel).transition(.opacity)
          } else {
            StillWave(levels: capture.levels, bars: 56, barWidth: 3)
              .padding(.horizontal, 32).foregroundStyle(.secondary)
              .transition(.opacity.combined(with: .scale(scale: 1.15)))
          }
        }
        .frame(minHeight: 60, maxHeight: 170).padding(.top, 48)
        Spacer()
        Spacer()
        ZStack {
          if recording { stop } else { ProgressView().controlSize(.large) }
        }
        .frame(minHeight: 124).padding(.bottom, 24)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(.systemBackground))
      .animation(.smooth(duration: 0.45), value: recording)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { leave }
        // a bar with nothing in it closes up, and the clock would jump when Cancel goes
        ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }
      }
      .navigationBarTitleDisplayMode(.inline)
    }
    .task(id: recording) {
      slow = false
      guard !recording else { return }
      try? await Task.sleep(for: .seconds(3))
      slow = !Task.isCancelled
    }
  }

  private var clock: some View {
    TimelineView(.periodic(from: take?.began ?? .now, by: 1)) { context in
      let length = take?.length ?? max(0, context.date.timeIntervalSince(take?.began ?? context.date))
      Text(NoteSound.clock(length))
        .accessibilityLabel(NoteSound.spoken(length)).accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("v2t.recorder.time")
    }
    .font(.system(size: clockSize, weight: .light)).monospacedDigit()
    .lineLimit(1).minimumScaleFactor(0.5).padding(.horizontal, 16)
  }

  /// A square says stop by its shape, and the words under it what becomes of the note.
  private var stop: some View {
    Button { Task { await capture.stopInApp() } } label: {
      VStack(spacing: 12) {
        ZStack {
          Circle().strokeBorder(.primary.opacity(0.35), lineWidth: 4)
          RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.red).frame(width: 34, height: 34)
        }
        .frame(width: 84, height: 84)
        Text("Stop and save").font(.subheadline).foregroundStyle(.secondary)
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("v2t.recorder.stop")
  }

  @ViewBuilder private var leave: some View {
    if recording {
      Button("Cancel") { cancelling = true }
        .accessibilityIdentifier("v2t.recorder.cancel")
        .confirmationDialog("Delete this recording?", isPresented: $cancelling, titleVisibility: .visible) {
          Button("Delete recording", role: .destructive) { Task { await capture.discard() } }
          Button("Keep recording", role: .cancel) {}
        }
    } else if slow {
      Button("Close") { capture.closeRecorder() }
    }
  }
}

/// The microphone's level, newest at the right edge and moving left, older bars fading out.
private struct LiveWave: View {
  let levels: [Float]
  let newest: Date
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private let barWidth: CGFloat = 3, pitch: CGFloat = 6

  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 60, paused: reduceMotion)) { context in
      // how far the newest bar has come in; with Reduce Motion the bars step instead of gliding
      let part = reduceMotion ? 1 : min(1, max(0, context.date.timeIntervalSince(newest) / NoteCapture.levelInterval))
      Canvas { canvas, size in
        for (back, level) in levels.suffix(Int(size.width / pitch) + 1).reversed().enumerated() {
          canvas.fillBar(x: size.width - pitch * (CGFloat(back) + part), width: barWidth, level: CGFloat(level), in: size)
        }
      }
    }
    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.35)],
                         startPoint: .leading, endPoint: .trailing))
    .accessibilityHidden(true)
  }
}

/// A whole recording in a few bars.
struct StillWave: View {
  let levels: [Float]
  var bars = 28
  var barWidth: CGFloat = 2

  var body: some View {
    let shape = NoteSound.condensed(levels, to: bars)
    Canvas { canvas, size in
      let pitch = (size.width - barWidth) / CGFloat(bars - 1)
      for (index, level) in shape.enumerated() {
        canvas.fillBar(x: CGFloat(index) * pitch, width: barWidth, level: CGFloat(level), in: size)
      }
    }
    .accessibilityHidden(true)
  }
}

private extension GraphicsContext {
  /// A round-ended bar around the middle; silence is a dot.
  func fillBar(x: CGFloat, width: CGFloat, level: CGFloat, in size: CGSize) {
    let height = max(width, level * size.height)
    fill(Path(roundedRect: CGRect(x: x, y: (size.height - height) / 2, width: width, height: height), cornerRadius: width / 2),
         with: .foreground)
  }
}
