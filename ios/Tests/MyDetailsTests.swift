import Foundation
import Testing
import UIKit
@testable import V2T

/// My details (#382): which entries a field's content type gets, and how typed letters narrow them.
struct MyDetailsTests {
  let details = MyDetails(givenName: "Alex", familyName: " Rivera ", emails: ["alex.rivera@example.com", "", "Alex@work.example"],
                          phones: ["+44 7700 900123"], street: "12 Market Street", city: "London", postcode: "N1 7AA", country: "")

  @Test func contentTypesMapToWhatTheyAskFor() {
    #expect(MyDetails.kind(for: .emailAddress) == .email)
    #expect(MyDetails.kind(for: .username) == .email)
    #expect(MyDetails.kind(for: .telephoneNumber) == .phone)
    #expect(MyDetails.kind(for: .name) == .fullName)
    #expect(MyDetails.kind(for: .fullStreetAddress) == .fullAddress)
    #expect(MyDetails.kind(for: .postalCode) == .postcode)
    #expect(MyDetails.kind(for: nil) == nil)
    for never in [UITextContentType.password, .newPassword, .oneTimeCode, .creditCardNumber, .URL] {
      #expect(MyDetails.kind(for: never) == nil, "\(never.rawValue)")
    }
  }

  @Test func blanksAreLeftOutAndPartsJoined() {
    #expect(details.values(for: .email) == ["alex.rivera@example.com", "Alex@work.example"])
    #expect(details.values(for: .fullName) == ["Alex Rivera"])
    #expect(details.values(for: .fullAddress) == ["12 Market Street, London N1 7AA"])
    #expect(details.values(for: .country).isEmpty)
  }

  @Test func typedLettersNarrowIgnoringCase() {
    #expect(details.offers(for: .email, typed: "") == ["alex.rivera@example.com", "Alex@work.example"])
    #expect(details.offers(for: .email, typed: "ALEX@") == ["Alex@work.example"])
    #expect(details.offers(for: .email, typed: "sam").isEmpty)
    // a field that already holds an entry in full is offered nothing more
    #expect(details.offers(for: .email, typed: "alex@work.example").isEmpty)
  }

  @Test func atMostThreeAndNoRepeats() {
    let many = MyDetails(emails: ["a@x.example", "A@x.example", "b@x.example", "c@x.example", "d@x.example"])
    #expect(many.offers(for: .email, typed: "") == ["a@x.example", "b@x.example", "c@x.example"])
  }

  @Test func savedAndLoadedThroughDefaults() throws {
    let defaults = try #require(UserDefaults(suiteName: "MyDetailsTests"))
    defaults.removePersistentDomain(forName: "MyDetailsTests")
    #expect(MyDetails.load(from: defaults) == MyDetails())
    details.save(to: defaults)
    #expect(MyDetails.load(from: defaults) == details)
  }
}
