import SwiftUI

/// Settings > My details (#382): your name, email addresses, phone numbers and address, edited in place on one page,
/// with no page under it. Saved as you type; the keyboard offers them in forms that ask for them.
struct MyDetailsPage: View {
  @EnvironmentObject var dictation: DictationService
  @State private var details = MyDetails.load()

  var body: some View {
    SettingsSubpage(title: "My details") {
      Section("Name") {
        TextField("First name", text: $details.givenName).accessibilityIdentifier("details.givenName")
        TextField("Last name", text: $details.familyName).accessibilityIdentifier("details.familyName")
      }
      .textInputAutocapitalization(.words)
      list("Email addresses", entry: "Email address", add: "Add email address", values: $details.emails, id: "email", keyboard: .emailAddress)
      list("Phone numbers", entry: "Phone number", add: "Add phone number", values: $details.phones, id: "phone", keyboard: .phonePad)
      Section {
        TextField("Street", text: $details.street).accessibilityIdentifier("details.street")
        TextField("City", text: $details.city).accessibilityIdentifier("details.city")
        TextField("Postcode", text: $details.postcode).accessibilityIdentifier("details.postcode")
          .textInputAutocapitalization(.characters)
        TextField("Country", text: $details.country).accessibilityIdentifier("details.country")
      } header: {
        Text("Address")
      } footer: {
        Text("Kept on this \(dictation.recommendation.deviceName). The v2t keyboard offers them in the suggestion bar when a form asks for your email, phone, name or address. Passwords stay with iOS.")
      }
      .textInputAutocapitalization(.words)
    }
    .autocorrectionDisabled()
    .onChange(of: details) { _, new in new.save() }
  }

  /// Entry `i` of `values`, read as blank once a delete has removed it (a row's field can outlive its entry).
  private static func item(_ i: Int, of values: Binding<[String]>) -> Binding<String> {
    Binding(get: { values.wrappedValue.indices.contains(i) ? values.wrappedValue[i] : "" },
            set: { if values.wrappedValue.indices.contains(i) { values.wrappedValue[i] = $0 } })
  }

  /// A list of entries of one kind, each a field of its own, with a row that adds a blank one.
  private func list(_ title: String, entry: String, add: String, values: Binding<[String]>, id: String, keyboard: UIKeyboardType) -> some View {
    Section(title) {
      ForEach(values.wrappedValue.indices, id: \.self) { i in
        TextField(entry, text: Self.item(i, of: values))
          .keyboardType(keyboard)
          .textInputAutocapitalization(.never)
          .accessibilityIdentifier("details.\(id).\(i)")
      }
      .onDelete { values.wrappedValue.remove(atOffsets: $0) }
      Button { values.wrappedValue.append("") } label: { Label(add, systemImage: "plus.circle.fill") }
        .accessibilityIdentifier("details.\(id).add")
    }
  }
}
