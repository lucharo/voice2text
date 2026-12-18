import SwiftUI

/// A switch and one link. A pasted link is checked by itself with a test note, so there is no button to find first.
/// Settings › Notes puts its Action button rows above them (`leading`); a setup link opens it on its own.
struct NoteWebhookView<Leading: View>: View {
  let webhook: NoteWebhook
  /// Opened from a setup link: check the link at once.
  var checkNow = false
  let title: String
  let leading: Leading
  @Environment(\.scenePhase) private var scenePhase
  /// What is being typed. It counts once it is submitted, has passed a check, or the page is left, so no note goes to
  /// half a link.
  @State private var link: String
  /// The link as last read from the setting. An editor left without an edit commits nothing, so it never undoes a link
  /// a setup link set meanwhile.
  @State private var loaded: String
  @State private var check: Check?

  private enum Check { case checking, arrived, problem(String) }

  init(webhook: NoteWebhook, checkNow: Bool = false, title: String = "Send notes", @ViewBuilder leading: () -> Leading) {
    self.webhook = webhook
    self.checkNow = checkNow
    self.title = title
    self.leading = leading()
    _link = State(initialValue: webhook.address)
    _loaded = State(initialValue: webhook.address)
  }

  private var valid: Bool { NoteWebhook.url(from: link) != nil }
  private var checking: Bool { if case .checking = check { true } else { false } }

  var body: some View {
    List {
      leading
      Section("Send notes") {
        Toggle("Send saved notes", isOn: Binding(get: { webhook.isOn }, set: { webhook.turn(on: $0) }))
          .accessibilityIdentifier("v2t.webhook.on")
      }
      if webhook.isOn {
        Section("Link") {
          TextField("Paste a link", text: $link)
            .keyboardType(.URL).textContentType(.URL)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .accessibilityLabel("Link").accessibilityIdentifier("v2t.webhook.address")
            .onSubmit {
              commit()
              Task { await checkLink() }
            }
          if !link.isEmpty, !valid {
            Label("A link starts with https://.", systemImage: "exclamationmark.triangle")
              .foregroundStyle(.secondary).accessibilityIdentifier("v2t.webhook.result")
          }
          switch check {
          case .checking: ProgressView("Checking…")
          case .arrived: Label("Connected", systemImage: "checkmark.circle").accessibilityIdentifier("v2t.webhook.result")
          case .problem(let why):
            HStack(alignment: .firstTextBaseline) {
              Label(why, systemImage: "exclamationmark.triangle").accessibilityIdentifier("v2t.webhook.result")
              Spacer()
              Button("Try again") { Task { await checkLink() } }.accessibilityIdentifier("v2t.webhook.test")
            }
          case nil: EmptyView()
          }
        }
        .onChange(of: link) { check = nil }
        // a pasted link is checked a moment after it lands; typing pushes the check back, and Return checks at once
        .task(id: link) {
          try? await Task.sleep(for: .seconds(1.5))
          guard !Task.isCancelled, link.trimmingCharacters(in: .whitespacesAndNewlines) != webhook.address else { return }
          await checkLink()
        }
        if link.isEmpty { GetALinkSection() }
      }
    }
    .task { if checkNow { await checkLink() } }
    .navigationTitle(title)
    .navigationBarTitleDisplayMode(.inline)
    .frame(maxWidth: 720)
    .frame(maxWidth: .infinity)
    .background(Color(.systemGroupedBackground))
    .onChange(of: webhook.address) { _, new in
      if link == loaded { link = new }
      loaded = new
    }
    .onDisappear(perform: commit)
    .onChange(of: scenePhase) { if scenePhase == .background { commit() } }
  }

  /// Waiting notes follow the link from here.
  private func commit() {
    guard link != loaded else { return }
    webhook.set(address: link)
    loaded = webhook.address
  }

  /// Sends a test note to what is typed. A link that passes counts at once; one that fails counts only once submitted
  /// or the page is left, so a half-typed link never gets a waiting note.
  private func checkLink() async {
    guard valid, !checking else { return }
    let checked = link
    check = .checking
    let problem = await webhook.test(address: checked)
    guard checked == link else { return }  // edited meanwhile: the answer is about the old link
    check = problem.map(Check.problem) ?? .arrived
    if problem == nil { commit() }
  }
}

extension NoteWebhookView where Leading == EmptyView {
  init(webhook: NoteWebhook, checkNow: Bool = false) {
    self.init(webhook: webhook, checkNow: checkNow) { EmptyView() }
  }
}

/// Asks before a setup link (`v2t://send-notes?link=…`) sends notes anywhere, since any page could open one.
struct NoteSetupLinkModifier: ViewModifier {
  @Environment(NoteCapture.self) private var capture
  @State private var offered: URL?
  @State private var accepted = false

  func body(content: Content) -> some View {
    content
      .onOpenURL { url in offered = NoteWebhook.setupLink(from: url) }
      .alert("Send your notes to \(offered?.host() ?? "this link")?", isPresented: Binding(get: { offered != nil }, set: { if !$0 { offered = nil } }),
             presenting: offered) { link in
        Button("Send notes") {
          capture.webhook?.turn(on: true)
          capture.webhook?.set(address: link.absoluteString)
          accepted = true
        }
        Button("Cancel", role: .cancel) {}
      } message: { _ in
        Text("Each note you save will go there: its text, date and id, never the recording.")
      }
      .sheet(isPresented: $accepted) {
        if let webhook = capture.webhook {
          NavigationStack {
            NoteWebhookView(webhook: webhook, checkNow: true)
              .toolbar { Button("Done") { accepted = false } }
          }
        }
      }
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

/// Where a link comes from, while none is set: a prompt for the AI agent on your computer, which sets up a receiver
/// and shows a code for this phone's camera, or the guide's steps for Zapier, Home Assistant and the like.
struct GetALinkSection: View {
  static let prompt = "Set up somewhere on this computer for the notes my v2t iPhone app sends, following "
    + "https://github.com/lucharo/voice2text/blob/main/v2t/skills/v2t-notes-receiver/SKILL.md, "
    + "then show me the QR code to scan with my iPhone."
  static let guide = URL(string: "https://v2t.luischav.es/iphone/#send-notes-to-a-link")!
  @State private var copied = false

  var body: some View {
    Section {
      Button {
        UIPasteboard.general.string = Self.prompt
        copied = true
      } label: {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text("Copy a prompt for your computer's agent")
            Text(copied ? "Copied. Paste it to Claude Code, Codex or Pi." : "It sets up a receiver and shows a code to scan.")
              .font(.footnote).foregroundStyle(.secondary)
          }
          Spacer(minLength: 8)
          Image(systemName: copied ? "checkmark" : "doc.on.doc")
        }
      }
      .accessibilityIdentifier("v2t.webhook.copyPrompt")
      Link(destination: Self.guide) { Text("Zapier, Home Assistant and others") }
        .accessibilityIdentifier("v2t.webhook.guide")
    } header: {
      Text("Get a link")
    }
  }
}
