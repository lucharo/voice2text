import Testing
@testable import V2T

/// What the Dictionary tab lists: each kind in its own section, in the chosen order, narrowed by the search.
@MainActor struct DictionaryListTests {
  let items = ["zeta", "Alpha", "mike => Mic", "beta", "Ay => A", "kilo => K"].compactMap(PersonalDictionary.item)

  func names(_ e: DictionaryEntries) -> [[String]] { [e.terms.map(\.line), e.replacements.map(\.line)] }

  @Test(arguments: [
    (DictionarySort.oldest, [["zeta", "Alpha", "beta"], ["mike => Mic", "Ay => A", "kilo => K"]]),
    (DictionarySort.newest, [["beta", "Alpha", "zeta"], ["kilo => K", "Ay => A", "mike => Mic"]]),
    // A to Z ignores case and sorts a replacement by what is heard
    (DictionarySort.alphabetical, [["Alpha", "beta", "zeta"], ["Ay => A", "kilo => K", "mike => Mic"]]),
  ])
  func eachSectionFollowsTheChosenOrder(sort: DictionarySort, expected: [[String]]) {
    #expect(names(DictionaryEntries(items, search: "", sort: sort)) == expected)
  }

  @Test func aSearchKeepsTheOrderAndMatchesEitherSide() {
    #expect(names(DictionaryEntries(items, search: " a ", sort: .alphabetical))
            == [["Alpha", "beta", "zeta"], ["Ay => A"]])
    #expect(names(DictionaryEntries(items, search: "mic", sort: .newest)) == [[], ["mike => Mic"]])
  }

  @Test func foldingASectionTwiceUnfoldsIt() {
    let one = DictionaryFolds.toggle("", "terms")
    let two = DictionaryFolds.toggle(one, "suggestions")
    #expect(DictionaryFolds.contains(two, "terms") && DictionaryFolds.contains(two, "suggestions"))
    #expect(!DictionaryFolds.contains(two, "replacements"))
    let back = DictionaryFolds.toggle(two, "terms")
    #expect(!DictionaryFolds.contains(back, "terms") && DictionaryFolds.contains(back, "suggestions"))
  }
}
