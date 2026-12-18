import Foundation
import UIKit

/// Your name, email addresses, phone numbers and address, kept on this device in the App Group's defaults, where the
/// keyboard reads them (#382). iOS AutoFill and the Keychain are closed to a third-party keyboard, so the keyboard
/// offers these in the suggestion bar when a field's content type asks for one of them. Never synced, never logged.
struct MyDetails: Codable, Equatable, Sendable {
  var givenName = ""
  var familyName = ""
  var emails: [String] = []
  var phones: [String] = []
  var street = ""
  var city = ""
  var postcode = ""
  var country = ""

  static let defaultsKey = "myDetails"

  static func load(from defaults: UserDefaults = Settings.shared.defaults) -> MyDetails {
    guard let data = defaults.data(forKey: defaultsKey) else { return MyDetails() }
    return (try? JSONDecoder().decode(MyDetails.self, from: data)) ?? MyDetails()
  }

  func save(to defaults: UserDefaults = Settings.shared.defaults) {
    defaults.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey)
  }

  /// What a field asks for, from its content type. A field with none gets nothing, as before; passwords, one-time
  /// codes and card details are never offered (iOS shows its own keyboard in password fields anyway).
  enum Kind: Equatable, Sendable {
    case email, phone, fullName, givenName, familyName, street, city, postcode, country, fullAddress
  }

  static func kind(for type: UITextContentType?) -> Kind? {
    switch type {
    case .emailAddress?, .username?: .email  // a sign-in's username is most often the email address
    case .telephoneNumber?: .phone
    case .name?: .fullName
    case .givenName?, .nickname?: .givenName
    case .familyName?: .familyName
    case .fullStreetAddress?: .fullAddress
    case .streetAddressLine1?: .street
    case .addressCity?, .addressCityAndState?: .city
    case .postalCode?: .postcode
    case .countryName?: .country
    default: nil
    }
  }

  /// Every entry of `kind`, blanks left out, in the order kept in the app.
  func values(for kind: Kind) -> [String] {
    let all: [String] = switch kind {
    case .email: emails
    case .phone: phones
    case .fullName: [[givenName, familyName].map(Self.trimmed).filter { !$0.isEmpty }.joined(separator: " ")]
    case .givenName: [givenName]
    case .familyName: [familyName]
    case .street: [street]
    case .city: [city]
    case .postcode: [postcode]
    case .country: [country]
    case .fullAddress: [[street, [city, postcode].map(Self.trimmed).filter { !$0.isEmpty }.joined(separator: " "), country]
      .map(Self.trimmed).filter { !$0.isEmpty }.joined(separator: ", ")]
    }
    return all.map(Self.trimmed).filter { !$0.isEmpty }
  }

  /// The entries to offer for a field holding `typed` before the cursor (on its line): those that start with it,
  /// ignoring case, but not one the field already holds in full. Up to three, as the bar has three slots.
  func offers(for kind: Kind, typed: String) -> [String] {
    let t = typed.lowercased()
    var seen = Set<String>()
    return values(for: kind).filter {
      let v = $0.lowercased()
      return v != t && v.hasPrefix(t) && seen.insert(v).inserted
    }.prefix(3).map { $0 }
  }

  var isEmpty: Bool { self == MyDetails() || Kind.allCases.allSatisfy { values(for: $0).isEmpty } }

  private static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension MyDetails.Kind: CaseIterable {}
