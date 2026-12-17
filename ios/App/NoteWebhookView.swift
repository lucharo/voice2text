import SwiftUI

/// Settings' row for sending saved notes to an address: off, on, or on with no address yet.
struct NoteWebhookRow: View {
  @Environment(NoteCapture.self) private var capture
  var body: some View {
    if let webhook = capture.webhook {
      NavigationLink { NoteWebhookView(webhook: webhook) } label: {
        LabeledContent("Send notes", value: !webhook.isOn ? "Off" : webhook.url == nil ? "Needs an address" : "On")
      }
      .accessibilityIdentifier("v2t.webhook.open")
    }
  }
}

struct NoteWebhookView: View {
  let webhook: NoteWebhook
  @Environment(\.scenePhase) private var scenePhase
  /// What is being typed. It counts once it is submitted or the page is left, so no note goes to half an address.
  @State private var address: String
  @State private var secret: String
  @State private var testing = false
  @State private var tested: Tested?

  private enum Tested { case arrived, problem(String) }

  init(webhook: NoteWebhook) {
    self.webhook = webhook
    _address = State(initialValue: webhook.address)
    _secret = State(initialValue: webhook.secret)
  }

  var body: some View {
    List {
      Section {
        Toggle("Send saved notes", isOn: Binding(get: { webhook.isOn }, set: { webhook.turn(on: $0) }))
          .accessibilityIdentifier("v2t.webhook.on")
      } footer: {
        Text("When this is on, each note you save leaves this device: v2t sends its text, date and id to the address you enter, never the recording.")
      }
      if webhook.isOn {
        Section {
          TextField("https://example.com/notes", text: $address)
            .keyboardType(.URL).textContentType(.URL)
            .accessibilityLabel("Address").accessibilityIdentifier("v2t.webhook.address")
          SecureField("Secret (optional)", text: $secret)
            .accessibilityIdentifier("v2t.webhook.secret")
        } header: {
          Text("Address")
        } footer: {
          if !address.isEmpty, NoteWebhook.url(from: address) == nil {
            Label("The address must start with https://.", systemImage: "exclamationmark.triangle")
          } else {
            Text("v2t sends the secret as `Authorization: Bearer` and keeps it in this device's keychain.")
          }
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .onSubmit(commit)
        .onChange(of: address) { tested = nil }
        .onChange(of: secret) { tested = nil }
        Section {
          Button("Send a test") { Task { await test() } }
            .disabled(testing || NoteWebhook.url(from: address) == nil)
            .accessibilityIdentifier("v2t.webhook.test")
          if testing { ProgressView("Sending…") }
          switch tested {
          case .arrived: Label("The test arrived", systemImage: "checkmark.circle").accessibilityIdentifier("v2t.webhook.result")
          case .problem(let why): Label(why, systemImage: "exclamationmark.triangle").accessibilityIdentifier("v2t.webhook.result")
          case nil: EmptyView()
          }
        }
      }
    }
    .navigationTitle("Send notes")
    .navigationBarTitleDisplayMode(.inline)
    .frame(maxWidth: 720)
    .frame(maxWidth: .infinity)
    .background(Color(.systemGroupedBackground))
    .onDisappear(perform: commit)
    .onChange(of: scenePhase) { if scenePhase == .background { commit() } }
  }

  private func commit() { webhook.set(address: address, secret: secret) }

  private func test() async {
    commit()
    testing = true
    tested = nil
    let problem = await webhook.test(address: address, secret: secret)
    testing = false
    tested = problem.map(Tested.problem) ?? .arrived
  }
}

/// A saved note's own line about sending: sent, waiting (with why, after a failed try), or kept here.
struct NoteSendingStatus: View {
  let note: VoiceNote
  let webhook: NoteWebhook

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      switch note.sending {
      case .sent: Label("Sent", systemImage: "checkmark.circle")
      case .waiting:
        VStack(alignment: .leading, spacing: 2) {
          Label("Waiting to send", systemImage: "clock")
          if let problem = webhook.problems[note.id] { Text(problem) }
        }
      case nil: if webhook.isSending { Label("Not sent", systemImage: "circle.dashed") }
      }
      Spacer()
      if webhook.isSending, note.sending != .sent {
        Button(note.sending == .waiting ? "Try now" : "Send") { webhook.sendNow(note.id) }
          .foregroundStyle(.tint)
          .accessibilityIdentifier("v2t.note.send")
      }
    }
    .font(.footnote).foregroundStyle(.secondary)
    .accessibilityElement(children: .contain).accessibilityIdentifier("v2t.note.sending")
  }
}
