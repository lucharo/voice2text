// PROTOTYPE, throwaway (#363): three looks for recording a note, on the real Notes tab with sample notes.
// Launch with V2T_NOTES_PROTO=A|B|C. V2T_NOTES_STEP=recording|saving|list holds one step; without it the flow plays:
// recording, saving, the list just after. V2T_NOTES_BAR=1 shows the switcher. Nothing here records or saves.
import SwiftUI

struct NotesPrototype: View {
  enum Variant: String, CaseIterable { case a = "A", b = "B", c = "C" }
  enum Step: String { case recording, saving, list }

  static var requested: Variant? { ProcessInfo.processInfo.environment["V2T_NOTES_PROTO"].flatMap(Variant.init) }
  private static let held = ProcessInfo.processInfo.environment["V2T_NOTES_STEP"].flatMap(Step.init)
  private static let bar = ProcessInfo.processInfo.environment["V2T_NOTES_BAR"] == "1"

  @State var variant: Variant
  @State private var step = Self.held ?? .recording
  @State private var began = Date.now
  @State private var stopped: Date?
  @State private var run = 0

  var body: some View {
    Group {
      switch variant {
      case .a: ProtoFullScreen(step: step, began: began, stopped: stopped, stop: stop)
      case .b: ProtoWritingPage(step: step, began: began, stopped: stopped, stop: stop)
      case .c: ProtoSheet(step: step, began: began, stopped: stopped, stop: stop)
      }
    }
    .overlay(alignment: .top) { if Self.bar { switcher } }
    .task(id: run) {
      began = .now.addingTimeInterval(-ProtoNote.lead)
      stopped = nil
      guard Self.held == nil else {
        if step != .recording { stopped = began.addingTimeInterval(ProtoNote.new.length) }
        return
      }
      step = .recording
      try? await Task.sleep(for: .seconds(ProtoNote.new.length - ProtoNote.lead))
      guard !Task.isCancelled else { return }
      stop()
    }
  }

  private func stop() {
    guard step == .recording else { return }
    stopped = .now
    withAnimation(.smooth(duration: 0.45)) { step = .saving }
    Task {
      try? await Task.sleep(for: .seconds(1.8))
      withAnimation(.smooth(duration: 0.5)) { step = .list }
    }
  }

  private var switcher: some View {
    HStack {
      ForEach(Variant.allCases, id: \.self) { v in
        Button(v.rawValue) { variant = v; run += 1 }.fontWeight(v == variant ? .bold : .regular)
      }
    }
    .buttonStyle(.bordered).padding(6).background(.yellow, in: .capsule)
  }
}

// MARK: sample notes

struct ProtoNote: Identifiable {
  let id: Int
  let day: String
  let time: String
  let length: TimeInterval
  let text: String
  static let lead: TimeInterval = 33  // the take is already this long when the screen opens
  static let new = ProtoNote(id: 1, day: "Today", time: "09:41", length: 42,
    text: pieces.joined(separator: " "))
  /// As v2t hears a 42 s note: a piece about every 12 s, and the rest once it stops.
  static let pieces = [
    "For the kitchen, measure the narrow wall before I order the shelves. The door has to open all the way, so check the depth with it open.",
    "I think three shelves is enough, with the deep one at the bottom for the pans. Ask Sam whether the old brackets are still in the shed.",
    "If they are, I only need the wood and some longer screws. The shop on the corner cuts to size on weekdays, so go on Thursday after lunch.",
    "And take a photo of the wall before I start.",
  ]
  static let saved = [
    ProtoNote(id: 2, day: "Today", time: "08:12", length: 11, text: "Try the park route on Saturday. Bring a flask if it's cold."),
    ProtoNote(id: 3, day: "Yesterday", time: "18:30", length: 17, text: "Pick up a new bike light and bring the old mount to check the fit."),
    ProtoNote(id: 4, day: "Yesterday", time: "13:05", length: 64, text: "Ideas for the talk. Open with the map, then the two photos. Keep the numbers for the end and leave five minutes for questions."),
  ]
  var clock: String { Self.clock(length) }
  static func clock(_ t: TimeInterval) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }
}

// MARK: waveform

/// Speech-like levels, the same for the same index, so a bar keeps its height as it scrolls.
enum ProtoLevels {
  static let rate = 10.0
  /// Words of 2 to 6 bars, a short gap between them and a breath now and then.
  private static func take(seed: Int) -> [Double] {
    var state = UInt64(seed + 11) &* 6364136223846793005 &+ 1442695040888963407
    func random() -> Double {
      state = state &* 6364136223846793005 &+ 1442695040888963407
      return Double(state >> 40) / Double(1 << 24)
    }
    var out: [Double] = []
    while out.count < 900 {
      for _ in 0..<(3 + Int(random() * 6)) {
        let bars = 2 + Int(random() * 5), loud = 0.35 + 0.65 * random()
        for b in 0..<bars {
          let arc = sin((Double(b) + 0.8) / (Double(bars) + 0.6) * .pi)
          out.append(min(1, max(0.06, loud * arc * (0.7 + 0.45 * random()))))
        }
        if random() > 0.45 { out.append(0.05 + 0.08 * random()) }
      }
      for _ in 0..<(2 + Int(random() * 5)) { out.append(0.02 + 0.03 * random()) }
    }
    return out
  }
  private static let takes = (0...4).map(take)
  static func level(_ i: Int, seed: Int = 0) -> Double { takes[seed % takes.count][i % 900] }
  /// The whole take in `count` bars: each bar the average of its part, scaled so the loudest fills the height.
  static func summary(_ count: Int, length: TimeInterval, seed: Int) -> [Double] {
    let total = max(count, Int(length * rate))
    let means = (0..<count).map { b in
      let from = b * total / count, to = max(from + 1, (b + 1) * total / count)
      return (from..<to).map { level($0, seed: seed) }.reduce(0, +) / Double(to - from)
    }
    let top = means.max() ?? 1
    return means.map { pow($0 / top, 1.3) }
  }
}

/// The live waveform: newest at the right edge, moving left, older bars fading at the left.
struct ProtoLiveWave: View {
  let began: Date
  let stopped: Date?
  var barWidth: CGFloat = 3
  var pitch: CGFloat = 6

  var body: some View {
    TimelineView(.animation(paused: stopped != nil)) { context in
      let elapsed = (stopped ?? context.date).timeIntervalSince(began) * ProtoLevels.rate
      let newest = Int(elapsed.rounded(.down)), part = elapsed - Double(newest)
      Canvas { g, size in
        let n = Int(size.width / pitch) + 2
        for k in 0..<n {
          let i = newest - k
          guard i >= 0 else { break }
          let grow = k == 0 ? part : 1
          let h = max(barWidth, ProtoLevels.level(i) * grow * size.height)
          let x = size.width - barWidth - CGFloat(Double(k) + part - 1) * pitch - pitch
          g.fill(Path(roundedRect: CGRect(x: x, y: (size.height - h) / 2, width: barWidth, height: h), cornerRadius: barWidth / 2),
                 with: .foreground)
        }
      }
    }
    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.35)],
                         startPoint: .leading, endPoint: .trailing))
    .accessibilityHidden(true)
  }
}

/// A finished note's shape, drawn once.
struct ProtoStillWave: View {
  let note: ProtoNote
  var bars = 28
  var barWidth: CGFloat = 2
  var body: some View {
    let levels = ProtoLevels.summary(bars, length: note.length, seed: note.id == 1 ? 0 : note.id)
    Canvas { g, size in
      let pitch = (size.width - barWidth) / CGFloat(bars - 1)
      for (i, v) in levels.enumerated() {
        let h = max(barWidth, v * size.height)
        g.fill(Path(roundedRect: CGRect(x: CGFloat(i) * pitch, y: (size.height - h) / 2, width: barWidth, height: h),
                    cornerRadius: barWidth / 2), with: .foreground)
      }
    }
    .accessibilityHidden(true)
  }
}

struct ProtoTimer: View {
  let began: Date
  let stopped: Date?
  var body: some View {
    TimelineView(.periodic(from: began, by: 0.25)) { context in
      Text(ProtoNote.clock(max(0, (stopped ?? context.date).timeIntervalSince(began)))).monospacedDigit()
    }
  }
}

/// Round stop button: a ring, and a square that says stop by its shape.
struct ProtoStop: View {
  var size: CGFloat = 76
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      ZStack {
        Circle().strokeBorder(.primary.opacity(0.35), lineWidth: size > 60 ? 4 : 3)
        RoundedRectangle(cornerRadius: size * 0.1, style: .continuous).fill(.red).frame(width: size * 0.4, height: size * 0.4)
      }
      .frame(width: size, height: size).contentShape(.circle)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Stop and save")
  }
}

// MARK: lists

struct ProtoList<Row: View>: View {
  let showsNew: Bool
  var showsMic = true
  @ViewBuilder let row: (ProtoNote) -> Row
  private var notes: [ProtoNote] { (showsNew ? [ProtoNote.new] : []) + ProtoNote.saved }
  var body: some View {
    List {
      ForEach(["Today", "Yesterday"], id: \.self) { day in
        Section(day) {
          ForEach(notes.filter { $0.day == day }) { note in
            NavigationLink { SavedNoteView(note: VoiceNote(id: UUID(), date: .now, text: note.text)) } label: { row(note) }
          }
        }
      }
    }
    .listStyle(.plain)
    .navigationTitle("Notes")
    .toolbar {
      if showsMic { ToolbarItem(placement: .topBarTrailing) { Button("Record a note", systemImage: "mic.fill") {} } }
    }
  }
}

/// A's row: the words, then the note's shape, its length and the time.
struct ProtoRowA: View {
  let note: ProtoNote
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(note.text).lineLimit(2)
      HStack(spacing: 8) {
        ProtoStillWave(note: note).frame(width: 84, height: 16)
        Text(note.clock).monospacedDigit()
        Spacer()
        Text(note.time).monospacedDigit()
      }
      .font(.subheadline).foregroundStyle(.secondary)
    }
    .padding(.vertical, 4)
  }
}

/// B's row: a written note, its first sentence as the title.
struct ProtoRowB: View {
  let note: ProtoNote
  var body: some View {
    let parts = note.text.split(separator: ". ", maxSplits: 1)
    VStack(alignment: .leading, spacing: 4) {
      Text(parts[0]).font(.headline).lineLimit(1)
      Text("\(Text("\(note.time) · \(note.clock)").foregroundStyle(.primary))  \(parts.count > 1 ? String(parts[1]) : "")")
        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
    }
    .padding(.vertical, 4)
  }
}

/// C's row: a voice message, its shape across the row with the words under it.
struct ProtoRowC: View {
  let note: ProtoNote
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 12) {
        ProtoStillWave(note: note, bars: 48, barWidth: 2.5).frame(height: 28)
        Text(note.clock).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
      }
      Text(note.text).lineLimit(2)
      Text(note.time).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
    }
    .padding(.vertical, 4)
  }
}

// MARK: A, the whole screen records

struct ProtoFullScreen: View {
  let step: NotesPrototype.Step
  let began: Date
  let stopped: Date?
  let stop: () -> Void

  var body: some View {
    ZStack {
      ProtoList(showsNew: step == .list) { ProtoRowA(note: $0) }
      if step != .list { recorder.zIndex(1).transition(.move(edge: .bottom).combined(with: .opacity)) }
    }
    .toolbar(step == .list ? .visible : .hidden, for: .tabBar, .navigationBar)
  }

  private var recorder: some View {
    VStack(spacing: 0) {
      HStack {
        Button("Cancel") {}.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary)
          .opacity(step == .recording ? 1 : 0)
        Spacer()
      }
      .padding(.horizontal, 16).padding(.top, 8)
      Spacer()
      ProtoTimer(began: began, stopped: stopped).font(.system(size: 76, weight: .light))
      Text(step == .recording ? "Recording" : "Saving…").font(.title3).foregroundStyle(.secondary)
        .contentTransition(.opacity).padding(.top, 4)
      ZStack {
        if step == .recording {
          ProtoLiveWave(began: began, stopped: stopped).transition(.opacity)
        } else {
          ProtoStillWave(note: .new, bars: 56, barWidth: 3).padding(.horizontal, 32).foregroundStyle(.secondary)
            .transition(.opacity.combined(with: .scale(scale: 1.15)))
        }
      }
      .frame(height: 170).padding(.top, 48)
      Spacer()
      Spacer()
      ZStack {
        if step == .recording {
          VStack(spacing: 12) {
            ProtoStop(size: 84, action: stop)
            Text("Stop and save").font(.subheadline).foregroundStyle(.secondary)
          }
        } else { ProgressView().controlSize(.large) }
      }
      .frame(height: 124).padding(.bottom, 24)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(.systemBackground))
  }
}

// MARK: B, the note writes itself

struct ProtoWritingPage: View {
  let step: NotesPrototype.Step
  let began: Date
  let stopped: Date?
  let stop: () -> Void
  var body: some View {
    ZStack {
      ProtoList(showsNew: step == .list) { ProtoRowB(note: $0) }
      if step != .list { page.zIndex(1).transition(.move(edge: .trailing)) }
    }
    .toolbar(step == .list ? .visible : .hidden, for: .tabBar, .navigationBar)
  }

  private var page: some View {
    VStack(spacing: 0) {
      ZStack {
        Text("New note").font(.headline)
        HStack {
          Button("Cancel") {}.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary)
            .opacity(step == .recording ? 1 : 0)
          Spacer()
        }
      }
      .padding(.horizontal, 16).padding(.top, 8)
      TimelineView(.periodic(from: began, by: 0.2)) { context in
        let t = (stopped ?? context.date).timeIntervalSince(began)
        let count = step == .recording ? (t > 37 ? 3 : 2) : 4
        VStack(alignment: .leading, spacing: 16) {
          Text("Today 09:41").font(.subheadline).foregroundStyle(.secondary)
          Text(ProtoNote.pieces.prefix(count).joined(separator: " ")).font(.title2).lineSpacing(5)
            .contentTransition(.opacity).animation(.smooth(duration: 0.6), value: count)
          if step == .recording {
            Image(systemName: "ellipsis").font(.title2).foregroundStyle(.secondary)
              .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.horizontal, 20).padding(.top, 28)
      Spacer()
      HStack(spacing: 16) {
        if step == .recording {
          ProtoTimer(began: began, stopped: stopped).font(.title3)
          ProtoLiveWave(began: began, stopped: stopped).frame(height: 44)
          ProtoStop(size: 52, action: stop)
        } else {
          ProgressView()
          Text("Saving note…")
          Spacer()
          ProtoTimer(began: began, stopped: stopped).foregroundStyle(.secondary)
        }
      }
      .frame(height: 52)
      .padding(.leading, 20).padding(.trailing, 12).padding(.vertical, 10)
      .glassEffect(.regular, in: .capsule)
      .padding(.horizontal, 16).padding(.bottom, 12)
    }
    .background(Color(.systemBackground))
  }
}

// MARK: C, a sheet over the list

struct ProtoSheet: View {
  let step: NotesPrototype.Step
  let began: Date
  let stopped: Date?
  let stop: () -> Void

  var body: some View {
    ZStack(alignment: .bottom) {
      ProtoList(showsNew: step == .list, showsMic: step == .list) { ProtoRowC(note: $0) }
      if step != .list {
        Color.black.opacity(0.25).ignoresSafeArea().zIndex(1).transition(.opacity)
        sheet.zIndex(2).transition(.offset(y: 420))
      }
    }
    .toolbar(step == .list ? .visible : .hidden, for: .tabBar)
  }

  private var sheet: some View {
    VStack(spacing: 20) {
      ZStack {
        VStack(spacing: 2) {
          Text(step == .recording ? "Recording note" : "Saving note…").font(.headline).contentTransition(.opacity)
          ProtoTimer(began: began, stopped: stopped).font(.subheadline).foregroundStyle(.secondary)
        }
        HStack {
          Button("Cancel") {}.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary)
            .opacity(step == .recording ? 1 : 0)
          Spacer()
        }
      }
      ZStack {
        if step == .recording { ProtoLiveWave(began: began, stopped: stopped).transition(.opacity) }
        else { ProtoStillWave(note: .new, bars: 56, barWidth: 3).foregroundStyle(.secondary).transition(.opacity) }
      }
      .frame(height: 88)
      ZStack {
        if step == .recording { ProtoStop(size: 72, action: stop) } else { ProgressView().controlSize(.large) }
      }
      .frame(height: 72)
    }
    .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 28)
    .frame(maxWidth: .infinity)
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 38, style: .continuous))
    .padding(.horizontal, 8)
  }
}
