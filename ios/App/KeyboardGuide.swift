import SwiftUI

/// First launch on iPhone only. Nothing is saved until Continue, even after going back or skipping.
struct KeyboardGuide: View {
  let finish: () -> Void
  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var page = Page.swipe
  @State private var selection = Choice(Settings.shared.dictationKeys)
  @State private var more = false
  private let original = Settings.shared.dictationKeys

  private enum Page: Int, CaseIterable {
    case swipe, words, dictate

    var title: String {
      switch self {
      case .swipe: "Swipe to type"
      case .words: "Find your words"
      case .dictate: "How will you dictate?"
      }
    }
  }

  private enum Choice: String, CaseIterable {
    case left = "Mic left", space = "Hold space", right = "Mic right", both = "Both"

    init(_ keys: DictationKeys) {
      switch keys.with {
      case .holdSpace: self = .space
      case .micKey: self = keys.micOnRight ? .right : .left
      case .both: self = .both
      }
    }

    func keys(keeping original: DictationKeys) -> DictationKeys {
      switch self {
      case .left, .right: DictationKeys(with: .micKey, micOnRight: self == .right)
      case .space: DictationKeys(with: .holdSpace, micOnRight: original.micOnRight)
      case .both: original
      }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if page != .swipe {
          Button("Back", systemImage: "chevron.left") { page = page == .words ? .swipe : .words }
            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
        }
        Spacer()
        Button("Skip", action: finish).frame(minHeight: 44).accessibilityIdentifier("guide.skip")
      }.padding(.horizontal, 20)
      ScrollView {
        VStack(spacing: 16) {
          Text(page.title).font(.title.bold()).multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader).accessibilityIdentifier("guide.title")
          illustration
          switch page {
          case .swipe: Text("Slide from H to I to type “hi”.").multilineTextAlignment(.center)
          case .words: Text("Tap a suggestion or reuse a recent dictation.").multilineTextAlignment(.center)
          case .dictate: choices
          }
        }.padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: 560).frame(maxWidth: .infinity)
      }.id(page)  // each page starts at its heading, even at the largest text size
      HStack(spacing: 8) {
        ForEach(Page.allCases, id: \.self) { item in
          Capsule().fill(item == page ? Color.primary : Color.secondary.opacity(0.35)).frame(width: item == page ? 16 : 6, height: 6)
        }
      }.accessibilityElement().accessibilityLabel("Page \(page.rawValue + 1) of \(Page.allCases.count)")
      Button {
        switch page {
        case .swipe: page = .words
        case .words: page = .dictate
        case .dictate:
          if selection != Choice(original) { Settings.shared.dictationKeys = selection.keys(keeping: original) }
          finish()
        }
      } label: { Text(page == .dictate ? "Continue" : "Next").frame(maxWidth: .infinity) }
      .buttonStyle(.borderedProminent).controlSize(.large).buttonBorderShape(.capsule)
      .padding(.horizontal, 24).padding(.vertical, 12).accessibilityIdentifier("guide.next")
    }
  }

  @ViewBuilder private var choices: some View {
    // Both is still available in Settings. Don't discard it when someone already uses it.
    let options = Choice.allCases.filter { $0 != .both || original.with == .both }
    if typeSize.isAccessibilitySize {
      ForEach(options, id: \.self) { choice in
        Button { selection = choice } label: {
          HStack {
            Text(choice.rawValue)
            Spacer()
            if selection == choice { Image(systemName: "checkmark") }
          }.frame(minHeight: 44).contentShape(Rectangle())
        }.accessibilityAddTraits(selection == choice ? .isSelected : [])
      }
    } else {
      Picker("Dictation key", selection: $selection) {
        ForEach(options, id: \.self) { choice in Text(choice.rawValue).tag(choice) }
      }.pickerStyle(.segmented).accessibilityIdentifier("guide.choices")
    }
    DisclosureGroup("More gestures", isExpanded: $more) {
      VStack(alignment: .leading, spacing: 12) {
        Label("Hold space and slide sideways to move the cursor.", systemImage: "arrow.left.and.right")
        Label("If two recorders appear, let go for the lower one or slide up for the other.", systemImage: "arrow.up")
      }.padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
    }.font(.subheadline).frame(minHeight: 44).padding(.horizontal, 8)
  }

  private var layout: String {
    switch selection {
    case .space: "space"
    case .left: "left"
    case .right: "right"
    case .both: original.micOnRight ? "bothRight" : "bothLeft"
    }
  }

  private var explanation: String {
    switch page {
    case .swipe: "Swipe from H to I."
    case .words: "The clock opens recent dictations. Suggestions are above the letters."
    case .dictate:
      switch selection {
      case .space: "Hold space and let go to dictate."
      case .left, .right: "Tap the mic key to dictate."
      case .both: "Hold space or tap the mic key to dictate."
      }
    }
  }

  private var illustration: some View {
    let large = typeSize.isAccessibilitySize
    let description = page == .dictate ? explanation + " If you see Apple’s mic below the keys, you can ignore it!" : explanation
    let right = selection.keys(keeping: original).micOnRight && selection != .space
    return VStack(spacing: 0) {
      if page == .words {
        if large {
          Text(explanation).frame(maxWidth: .infinity, alignment: .leading)
        } else {
          HStack {
            Text("Recent dictations").frame(maxWidth: .infinity, alignment: .leading)
            Text("Suggestions").frame(maxWidth: .infinity)
          }.padding(.horizontal, 8)
        }
      }
      Image("guide-" + layout).resizable().scaledToFit().clipShape(.rect(cornerRadius: 16))
        .padding(.vertical, 24)
        .overlay { marks(right: right) }
      if page == .dictate {
        if large {
          Text(description).frame(maxWidth: .infinity, alignment: .leading)
        } else {
          HStack {
            if right { Spacer(minLength: 0) }
            Text(selection == .space ? "Hold, then let go to dictate" : selection == .both ? "Hold space or tap" : "Tap to dictate")
            if right { Spacer().frame(width: 24) } else { Spacer() }
            Text("Ignore Apple’s mic").foregroundStyle(.secondary).multilineTextAlignment(.trailing)
          }.padding(.horizontal, 8)
        }
      }
    }
    .font(.subheadline.weight(.medium))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(description)
    .accessibilityIdentifier("guide.preview." + layout)
  }

  /// Positions on the five 1206 × 1005 extension captures, aligned on the system row below the keys.
  private func marks(right: Bool) -> some View {
    Canvas { context, size in
      let w = size.width, h = size.height - 48
      func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * w, y: 24 + y * h) }
      func arrow(_ from: CGPoint, _ to: CGPoint) {
        var line = Path(); line.move(to: from); line.addLine(to: to)
        let a = atan2(from.y - to.y, from.x - to.x)
        for angle in [a - 0.54, a + 0.54] {
          line.move(to: to); line.addLine(to: CGPoint(x: to.x + 6 * cos(angle), y: to.y + 6 * sin(angle)))
        }
        context.stroke(line, with: .color(.blue), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
      }
      switch page {
      case .swipe:
        var line = Path(); line.move(to: p(0.60, 0.39)); line.addQuadCurve(to: p(0.75, 0.23), control: p(0.72, 0.35))
        context.stroke(line, with: .color(.blue.opacity(0.55)), style: StrokeStyle(lineWidth: 9, lineCap: .round))
        context.stroke(Path(ellipseIn: CGRect(x: w * 0.75 - 8, y: 24 + h * 0.23 - 8, width: 16, height: 16)), with: .color(.blue), lineWidth: 2)
      case .words:
        arrow(CGPoint(x: w * 0.18, y: 3), p(0.15, 0.026))
        arrow(CGPoint(x: w * 0.74, y: 3), p(0.78, 0.032))
      case .dictate:
        let x: CGFloat = selection == .space ? 0.49 : right ? 0.78 : 0.29
        let start: CGFloat = selection == .space ? 0.35 : right ? 0.45 : 0.23
        arrow(CGPoint(x: start * w, y: size.height - 3), p(x, 0.745))
        arrow(CGPoint(x: w * 0.86, y: size.height - 3), p(0.89, 0.934))
      }
    }
  }
}
