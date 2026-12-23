import Testing

@testable import V2TMac

struct CohereNanoTests {
  @Test func aPieceTooShortToHearGetsSilenceAfterIt() {
    #expect(CohereNano.padded([0.5, 0.25]) == [0.5, 0.25] + [Float](repeating: 0, count: 7_998))
  }

  @Test func aLongerPieceStaysAsItWasSaid() {
    let piece = [Float](repeating: 0.5, count: 8_000)
    #expect(CohereNano.padded(piece[...]) == piece)
  }
}
