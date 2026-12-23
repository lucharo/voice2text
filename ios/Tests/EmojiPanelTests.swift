import Foundation
import Testing
import UIKit

/// The emoji panel's font-swap budget (EmojiFont, compiled in from the keyboard): it must exceed what the grid
/// can show, or the redraw after a swap would set off the next swap, forever.
@MainActor struct EmojiPanelTests {
  struct Grid: Sendable {
    let viewport: CGSize, cell: CGSize, vertical: Bool, expected: Int
  }

  // the grid sizes EmojiPanel.sizeCells gives: iPhone (5 rows of 37 pt), 11-inch iPad portrait, 13-inch landscape,
  // then expanded to browse every emoji (#384), scrolling up and down: iPhone, 11-inch iPad portrait
  nonisolated static let grids: [Grid] = [
    Grid(viewport: CGSize(width: 402, height: 188), cell: CGSize(width: 42, height: 37), vertical: false, expected: 120),
    Grid(viewport: CGSize(width: 834, height: 290), cell: CGSize(width: 58, height: 48), vertical: false, expected: 198),
    Grid(viewport: CGSize(width: 1376, height: 414), cell: CGSize(width: 79, height: 69), vertical: false, expected: 234),
    Grid(viewport: CGSize(width: 402, height: 425), cell: CGSize(width: 43, height: 37), vertical: true, expected: 240),
    Grid(viewport: CGSize(width: 834, height: 590), cell: CGSize(width: 58, height: 48), vertical: true, expected: 398),
  ]

  @Test(arguments: grids)
  func theSwapBudgetExceedsTwoScreensOfTheGrid(_ g: Grid) {
    let limit = EmojiFont.limit(viewport: g.viewport, cell: g.cell, vertical: g.vertical)
    #expect(limit == g.expected)
    // the cells on screen at once: part of one more column at the edges of the strip, of one more row in the browser
    let fit = (rows: g.viewport.height / g.cell.height, columns: g.viewport.width / g.cell.width)
    let rows = g.vertical ? Int(fit.rows.rounded(.up)) + 1 : Int(fit.rows)
    let columns = g.vertical ? Int(fit.columns) : Int(fit.columns.rounded(.up)) + 1
    #expect(limit > 2 * rows * columns)
  }

  struct Screen: Sendable {
    let panel: CGFloat, screenHeight: CGFloat, extra: CGFloat
  }

  // an iPhone 17 Pro in portrait (to 60% of its 874 pt), the same iPhone in landscape (already taller than 60%),
  // a 13-inch iPad in portrait (capped at 300 pt more)
  nonisolated static let screens: [Screen] = [
    Screen(panel: 300, screenHeight: 874, extra: 224),
    Screen(panel: 250, screenHeight: 402, extra: 0),
    Screen(panel: 480, screenHeight: 1376, extra: 300),
  ]

  @Test(arguments: screens)
  func browsingEveryEmojiGrowsTheKeyboardWithinTheScreen(_ s: Screen) {
    #expect(EmojiPanel.browseExtra(panel: s.panel, screenHeight: s.screenHeight) == s.extra)
  }
}
