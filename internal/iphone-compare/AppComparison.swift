// Throwaway: does showing just the next setup action and dropping redundant labels help?
#if !DEBUG || !targetEnvironment(simulator)
#error("The comparison must never be built for release or a device")
#endif
import SwiftUI

@MainActor @Observable final class AppComparison {
  static let shared = AppComparison()
  let screen = ProcessInfo.processInfo.environment["V2T_COMPARE_SCREEN"] ?? ""
  var trimmed = ProcessInfo.processInfo.environment["V2T_COMPARE_VARIANT"] == "B"
}

/// Manual launches can flip in place. Automated A/B shots keep all controls unobstructed.
struct ComparisonBar: ViewModifier {
  func body(content: Content) -> some View {
    let comparison = AppComparison.shared
    content.safeAreaInset(edge: .bottom, spacing: 0) {
      if !comparison.screen.isEmpty, ProcessInfo.processInfo.environment["V2T_COMPARE_CAPTURE"] != "1" {
        HStack {
          Button("Previous", systemImage: "chevron.left") { comparison.trimmed.toggle() }.labelStyle(.iconOnly)
          Text(comparison.trimmed ? "B · Less" : "A · Current")
          Button("Next", systemImage: "chevron.right") { comparison.trimmed.toggle() }.labelStyle(.iconOnly)
        }
        .dynamicTypeSize(...DynamicTypeSize.large)
        .padding(12).background(.regularMaterial, in: Capsule())
      }
    }
  }
}
