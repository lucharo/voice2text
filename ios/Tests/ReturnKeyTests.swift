import Testing
import UIKit
import V2TKeyboardCore

/// The return key in each kind of field, the held key's menu and the number pad's delete, against Apple's iOS 27.2
/// keyboard, photographed on the same Simulator.
@MainActor struct ReturnKeyTests {
  @Test func eachFieldsReturnIsApples() {
    let types: [UIReturnKeyType] = [.default, .go, .google, .join, .next, .route, .search, .send, .yahoo, .done, .emergencyCall, .continue]
    #expect(types.map { ReturnKey($0, .spanish, isPad: false, waits: false) } == [
      ReturnKey(word: "intro", symbol: "return.left"),
      ReturnKey(word: "ir", symbol: "arrow.right", finishes: true),
      ReturnKey(word: "buscar", symbol: "magnifyingglass", finishes: true),
      ReturnKey(word: "unirse", symbol: "arrow.right", finishes: true),
      ReturnKey(word: "siguiente", symbol: "chevron.right"),
      ReturnKey(word: "ir", symbol: "arrow.right", finishes: true),
      ReturnKey(word: "buscar", symbol: "magnifyingglass", finishes: true),
      ReturnKey(word: "enviar", symbol: "arrow.up", finishes: true),
      ReturnKey(word: "buscar", symbol: "magnifyingglass", finishes: true),
      ReturnKey(word: "OK", symbol: "checkmark", finishes: true),
      ReturnKey(word: "intro", symbol: "return.left"),
      ReturnKey(word: "siguiente", symbol: "chevron.right"),
    ])
  }

  @Test func theIPadsReturnShowsItsWord() {
    #expect(ReturnKey(.search, .english, isPad: true, waits: false) == ReturnKey(word: "search", symbol: nil))
    #expect(ReturnKey(.default, .english, isPad: true, waits: false) == ReturnKey(word: "return", symbol: "return.left"))
  }

  typealias RGB = [Int]

  /// The colour at each point of the keys, drawn as on an iPhone 17 Pro over the grey the system puts behind them.
  func picture(_ layout: KeyboardLayout, style: UIUserInterfaceStyle = .light, _ key: ReturnKey = ReturnKey(word: "return"),
               touched: (KeyboardView) -> Void = { _ in }) -> (CGPoint) -> RGB {
    let cg = PadKeyboardRenderTests.render(layout, scale: 3, style: style, returnKey: key, touched: touched).cgImage!
    let data = [UInt8](cg.dataProvider!.data! as Data), row = cg.bytesPerRow, pixel = cg.bitsPerPixel / 8
    return { p in
      let i = Int(p.y * 3) * row + Int(p.x * 3) * pixel
      return [Int(data[i + 2]), Int(data[i + 1]), Int(data[i])]  // BGRA in the renderer's format
    }
  }

  func near(_ a: RGB, _ b: RGB) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 3 } }

  /// The box round what is drawn on `key`: every point whose colour is not the key's own.
  func drawn(on key: CGRect, in picture: (CGPoint) -> RGB) -> CGRect {
    let inside = key.insetBy(dx: 6, dy: 4), own = picture(CGPoint(x: inside.minX, y: key.midY))
    var box = CGRect.null
    for y in stride(from: inside.minY, to: inside.maxY, by: 1 / 3) {
      for x in stride(from: inside.minX, to: inside.maxX, by: 1 / 3) where zip(picture(CGPoint(x: x, y: y)), own).contains(where: { abs($0 - $1) > 8 }) {
        box = box.union(CGRect(x: x, y: y, width: 1 / 3, height: 1 / 3))
      }
    }
    return box
  }

  @Test(arguments: [
    (UIUserInterfaceStyle.light, ReturnKey(word: "go", symbol: "arrow.right", finishes: true), [0, 122, 255]),
    (.dark, ReturnKey(word: "go", symbol: "arrow.right", finishes: true), [0, 122, 255]),
    (.light, ReturnKey(word: "next", symbol: "chevron.right"), [255, 255, 255]),
    (.light, ReturnKey(word: "send", symbol: "arrow.up", finishes: true, waits: true), [192, 193, 197]),
  ])
  func theKeysColourSaysWhatReturnDoes(style: UIUserInterfaceStyle, key: ReturnKey, colour: [Int]) throws {
    let layout = KeyboardLayout(width: 402)
    let frame = try #require(layout.keys.first { $0.action == .returnKey }).frame
    let picture = picture(layout, style: style, key)
    let own = picture(CGPoint(x: frame.minX + 6, y: frame.midY))
    #expect(near(own, colour), "\(own)")
    #expect(!drawn(on: frame, in: picture).isNull)
  }

  /// Under a finger Apple's blue key is a plain one, the others darken, and one that waits stays as it is.
  @Test(arguments: [
    (UIUserInterfaceStyle.light, ReturnKey(word: "go", symbol: "arrow.right", finishes: true), [255, 255, 255], [0, 0, 0]),
    (.dark, ReturnKey(word: "go", symbol: "arrow.right", finishes: true), [69, 69, 69], [255, 255, 255]),
    (.light, ReturnKey(word: "next", symbol: "arrow.right"), [197, 198, 204], [0, 0, 0]),
    (.light, ReturnKey(word: "go", symbol: "arrow.right", finishes: true, waits: true), [192, 193, 197], [173, 174, 177]),
  ])
  func aPressedReturnLooksAsApples(style: UIUserInterfaceStyle, key: ReturnKey, colour: [Int], arrow: [Int]) throws {
    let layout = KeyboardLayout(width: 402)
    let frame = try #require(layout.keys.first { $0.action == .returnKey }).frame
    let own = CGPoint(x: frame.minX + 6, y: frame.midY), shaft = CGPoint(x: frame.midX, y: frame.midY - 1.7)
    let finger = KeyboardFeelTests.Finger()
    finger.point = CGPoint(x: frame.midX, y: frame.midY)
    for drawnAgain in [false, true] {
      let pressed = picture(layout, style: style, key) { view in
        view.touchesBegan([finger], with: nil)
        if drawnAgain { view.setShift(.on, manual: false) }  // which draws every key's label
      }
      #expect(near(pressed(own), colour) && near(pressed(shaft), arrow), "\(drawnAgain): \(pressed(own)) \(pressed(shaft))")
    }
    let before = picture(layout, style: style, key)
    let after = picture(layout, style: style, key) { view in
      view.touchesBegan([finger], with: nil)
      view.touchesEnded([finger], with: nil)
    }
    #expect(after(own) == before(own) && after(shaft) == before(shaft), "\(after(own)) \(after(shaft))")
  }

  /// Apple's: 17.3 by 14.3 points for "go", its middle 1.7 above the key's; 19.7 wide for a new line.
  @Test func theSymbolsAreApplesSize() throws {
    let layout = KeyboardLayout(width: 402)
    let frame = try #require(layout.keys.first { $0.action == .returnKey }).frame
    let go = drawn(on: frame, in: picture(layout, ReturnKey(word: "go", symbol: "arrow.right", finishes: true)))
    #expect(abs(go.width - 17.3) < 1 && abs(go.height - 14.3) < 1, "\(go)")
    #expect(abs(frame.midY - go.midY - 1.7) < 0.7, "\(go) in \(frame)")
    let newline = drawn(on: frame, in: picture(layout))
    #expect(abs(newline.width - 19.7) < 1, "\(newline)")
  }

  /// Apple's: 24.3 points wide on the number pad, 20.3 beside the letters.
  @Test(arguments: [(KeyboardField.numberPad, 24.3), (.standard, 20.3)])
  func deleteIsApplesSize(field: KeyboardField, width: CGFloat) throws {
    let layout = KeyboardLayout(width: 402, page: field.isPad ? .numbers : .letters, field: field)
    let frame = try #require(layout.keys.first { $0.action == .delete }).frame
    let box = drawn(on: frame, in: picture(layout))
    #expect(abs(box.width - width) < 1, "\(box)")
  }

  /// Apple marks the choice under the finger in grey and leaves its letter as it is; blue is the return key's.
  @Test func aHeldKeysMenuMarksTheChoiceInGrey() throws {
    let menu = PreviewLayer(), traits = UITraitCollection(userInterfaceStyle: .light)
    let letters = ["e", "é", "è"], reach = CGRect(x: 0, y: -40, width: 402, height: 260), key = CGRect(x: 86, y: 60, width: 33, height: 43)
    for chosen in [0, 2] {
      menu.showAlternatives(letters, chosen: chosen, start: 0, over: key, in: reach, traits: traits)
      let texts = (menu.sublayers ?? []).compactMap { $0 as? CATextLayer }.filter { !$0.isHidden }
      #expect(texts.map { $0.string as? String } == letters)
      #expect(texts.allSatisfy { $0.foregroundColor == UIColor.label.resolvedColor(with: traits).cgColor && $0.backgroundColor == nil })
      let marks = (menu.sublayers ?? []).filter { $0.backgroundColor != nil && !$0.isHidden }
      #expect(marks.count == 1)
      #expect(marks.first?.frame.midX == texts[chosen].frame.midX)
    }
    // The tint, checked over the menus Apple's was sampled on, and over our own dark one: Apple's is glass, lighter or
    // darker with what is behind it, so ours has another grey and the same step up from it.
    for (style, behind, grey) in [(UIUserInterfaceStyle.light, 255.0, [226, 226, 229]), (.dark, 93, [102, 102, 104]), (.dark, 69, [87, 87, 90])] {
      menu.showAlternatives(letters, chosen: 0, start: 0, over: key, in: reach, traits: UITraitCollection(userInterfaceStyle: style))
      let mark = CIColor(color: UIColor(cgColor: try #require((menu.sublayers ?? []).first { $0.backgroundColor != nil && !$0.isHidden }?.backgroundColor)))
      let seen = [mark.red, mark.green, mark.blue].map { Int((255 * $0 * mark.alpha + behind * (1 - mark.alpha)).rounded()) }
      #expect(near(seen, grey), "\(seen)")
    }
    menu.show(text: "e", over: key, in: reach, traits: traits)
    #expect(!(menu.sublayers ?? []).contains { $0.backgroundColor != nil && !$0.isHidden }, "a letter's balloon has no mark")
  }
}
