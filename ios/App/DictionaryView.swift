import SwiftUI

/// The Dictionary tab: whether it syncs through iCloud first, then one field that adds a word or a
/// `heard => written` replacement, then the entries, each editable where it stands. Same file and format as the
/// Mac app; "Edit as text" opens the file itself.
struct DictionaryView: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage(DictionarySort.key) private var sort = DictionarySort.newest
  /// The sections folded away, by name, comma-separated.
  @AppStorage("dictionaryCollapsed") private var collapsed = ""
  @State private var search = ""
  @State private var error: String?
  @State private var moving: PersonalDictionary.Item?
  @State private var edits = DictionaryEdits()

  var body: some View {
    let items = dictionary.items
    let e = DictionaryEntries(items, search: search, sort: sort)
    let missing = edits.missingRows(in: items)
    List {
      Section {
        ICloudBanner()
        DictionaryAddField(error: $error)
      }
      Section {
        if isOpen("terms") {
          ForEach(e.terms) { item in
            InlineEntryRow(item: item, edits: $edits)
              .swipeActions(edge: .leading) { Button("Replace…") { moving = item }.tint(.indigo) }
          }
          .onDelete { remove($0, from: e.terms) }
        }
      } header: { header("Spell exactly · \(e.terms.count)", "terms") } footer: {
        if isOpen("terms"), !e.terms.isEmpty { TermsNeedCleanup() }
      }
      Section {
        if isOpen("replacements") {
          ForEach(e.replacements) { item in
            InlineEntryRow(item: item, edits: $edits)
              .swipeActions(edge: .leading) { Button("Spell…") { moving = item }.tint(.indigo) }
          }
          .onDelete { remove($0, from: e.replacements) }
        }
      } header: { header("Replace · \(e.replacements.count)", "replacements") }
      Section {
        if isOpen("suggestions") { PersonalLearningRows() }
      } header: { header("Suggestions", "suggestions") }
    }
    .environment(\.defaultMinListRowHeight, 26)
    .listSectionSpacing(.compact)
    .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
    .navigationTitle("Dictionary")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { ToolbarItem(placement: .topBarTrailing) { DictionaryMenu(sort: $sort, edits: $edits) } }
    .sheet(item: $moving) { item in
      let isTerm = if case .term = item.kind { true } else { false }
      DictionaryEntryEditor(item: item, asReplacement: isTerm)
    }
    // the keyboard may have added a word while v2t was in the background
    .onAppear { dictionary.reload() }
    .onChange(of: scenePhase) { _, phase in if phase == .active { dictionary.reload() } }
    .alert("Couldn't add that", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
      Button("OK", role: .cancel) {}
    } message: { Text(error ?? "") }
    .alert("Couldn't save that", isPresented: Binding(get: { edits.error != nil }, set: { if !$0 { edits.error = nil } })) {
      Button("OK", role: .cancel) {}
    } message: { Text(edits.error ?? "") }
    .alert("Couldn't save that", isPresented: .constant(!missing.isEmpty && edits.error == nil), presenting: missing) { drafts in
      Button("Copy") {
        UIPasteboard.general.string = drafts.values.sorted().joined(separator: "\n")
        for line in drafts.keys { edits.rows[line] = nil }
      }
      Button("Discard", role: .destructive) { for line in drafts.keys { edits.rows[line] = nil } }
    } message: { drafts in
      Text("The original entry changed or was deleted. Your unsaved text:\n\n\(drafts.values.sorted().joined(separator: "\n"))")
    }
  }

  /// A section shows its rows unless folded; a search shows every match.
  func isOpen(_ name: String) -> Bool { !search.isEmpty || !DictionaryFolds.contains(collapsed, name) }

  func header(_ title: String, _ name: String) -> some View {
    let open = isOpen(name)
    return Button { collapsed = DictionaryFolds.toggle(collapsed, name) } label: {
      HStack {
        Text(title)
        Spacer()
        Image(systemName: "chevron.down")
          .font(.footnote.weight(.semibold))
          .rotationEffect(.degrees(open ? 0 : -90))
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(!search.isEmpty)
    .accessibilityIdentifier("v2t.dict.section.\(name)")
    .accessibilityValue(open ? "Expanded" : "Collapsed")
  }

  func remove(_ offsets: IndexSet, from items: [PersonalDictionary.Item]) {
    for i in offsets { try? dictionary.remove(items[i].line) }
    iCloud.sync()
  }
}

/// The order the entries show in. The file keeps them in the order they were added.
enum DictionarySort: String, CaseIterable, Identifiable {
  case newest, oldest, alphabetical
  static let key = "dictionarySort"
  var id: Self { self }
  var title: String {
    switch self {
    case .newest: "Newest first"
    case .oldest: "Oldest first"
    case .alphabetical: "A to Z"
    }
  }
}

/// Which sections are folded, kept as one comma-separated string so it fits in `@AppStorage`.
enum DictionaryFolds {
  static func contains(_ folds: String, _ name: String) -> Bool { folds.split(separator: ",").contains { $0 == name } }
  static func toggle(_ folds: String, _ name: String) -> String {
    var set = Set(folds.split(separator: ",").map(String.init))
    if set.remove(name) == nil { set.insert(name) }
    return set.sorted().joined(separator: ",")
  }
}

// MARK: - Shared pieces

/// What the iCloud line says for each sync state, with the symbol beside it and the one action it offers.
struct ICloudSummary: Equatable {
  enum Action: Equatable { case turnOn, retry }
  let symbol: String
  let title: String
  let detail: String
  let action: Action?

  static func of(_ status: ICloudSync.Status, syncing: Bool, lastSynced: Date?, device: String, now: Date = .now) -> ICloudSummary {
    // a sync running replaces whatever the last one said, a failure's Try again included
    if syncing, status != .off {
      return .init(symbol: "arrow.triangle.2.circlepath.icloud", title: "Syncing…", detail: "With your Mac, iPhone and iPad", action: nil)
    }
    switch status {
    case .off:
      return .init(symbol: "icloud.slash", title: "iCloud sync off", detail: "Only on this \(device)", action: .turnOn)
    case .waitingForICloud:
      return .init(symbol: "icloud", title: "Waiting for iCloud", detail: "Sign in to iCloud in Settings", action: nil)
    case .tooLarge(let bytes):
      return .init(symbol: "exclamationmark.icloud", title: "Not synced",
                   detail: "An entry or your kept words take \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)), over iCloud's 1 MB",
                   action: nil)
    case .failed(let reason):
      return .init(symbol: "exclamationmark.icloud", title: "Not synced", detail: reason, action: .retry)
    case .synced:
      let when = lastSynced.map { " · " + ago($0, now: now) } ?? ""
      return .init(symbol: "checkmark.icloud", title: "Synced with iCloud", detail: "Mac, iPhone and iPad" + when, action: nil)
    }
  }

  /// "just now" under a minute, else "5 min ago", "3 h ago", "2 d ago".
  static func ago(_ date: Date, now: Date) -> String {
    let s = max(0, now.timeIntervalSince(date))
    if s < 60 { return "just now" }
    if s < 3600 { return "\(Int(s / 60)) min ago" }
    if s < 86400 { return "\(Int(s / 3600)) h ago" }
    return "\(Int(s / 86400)) d ago"
  }
}

/// The iCloud state as a row: symbol, what it is, how long ago, and Turn on or Try again where that applies.
struct ICloudBanner: View {
  @EnvironmentObject var iCloud: ICloudSync

  var body: some View {
    TimelineView(.periodic(from: .now, by: 30)) { context in
      let s = ICloudSummary.of(iCloud.status, syncing: iCloud.syncing, lastSynced: iCloud.lastSynced,
                               device: UIDevice.current.model, now: context.date)
      HStack(spacing: 12) {
        Image(systemName: s.symbol).font(.title3).frame(width: 28)
          .foregroundStyle(s.action == .turnOn ? Color.secondary : Color.accentColor)
        VStack(alignment: .leading, spacing: 1) {
          Text(s.title).font(.subheadline.weight(.semibold))
          Text(s.detail).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            .accessibilityIdentifier("v2t.dict.iCloudStatus")
        }
        Spacer(minLength: 8)
        switch s.action {
        case .turnOn: Button("Turn on") { iCloud.enabled = true }.buttonStyle(.borderedProminent).controlSize(.small)
            .accessibilityIdentifier("v2t.dict.iCloudOn")
        case .retry: Button("Try again") { iCloud.sync() }.buttonStyle(.bordered).controlSize(.small)
        case nil: EmptyView()
        }
      }
      .accessibilityElement(children: .contain)
    }
  }
}

/// The add field: a word, or `heard => written`.
struct DictionaryAddField: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  @State private var text = ""
  @Binding var error: String?

  var body: some View {
    HStack {
      Image(systemName: "plus.circle.fill").foregroundStyle(Color.accentColor)
      TextField("Add a word, or heard => written", text: $text)
        .font(.system(size: 17))
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .submitLabel(.done)
        .onSubmit(add)
        .accessibilityIdentifier("v2t.dict.add")
    }
  }

  func add() {
    let t = text.trimmingCharacters(in: .whitespaces)
    guard !t.isEmpty else { return }
    do {
      if let r = t.range(of: "=>") {
        try dictionary.addReplacement(heard: String(t[..<r.lowerBound]), written: String(t[r.upperBound...]))
      } else {
        try dictionary.addTerm(t)
      }
      text = ""
      iCloud.sync()
    } catch { self.error = error.localizedDescription }
  }
}

/// Edits one entry: what it says, whether it is a word to spell or a replacement, or deletes it.
struct DictionaryEntryEditor: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  @Environment(\.dismiss) private var dismiss
  let item: PersonalDictionary.Item
  @State private var isReplacement: Bool
  @State private var heard: String
  @State private var written: String
  @State private var error: String?

  init(item: PersonalDictionary.Item, asReplacement: Bool? = nil) {
    self.item = item
    switch item.kind {
    case .term(let t):
      _isReplacement = State(initialValue: asReplacement ?? false)
      _heard = State(initialValue: "")
      _written = State(initialValue: t)
    case .replacement(let h, let w):
      _isReplacement = State(initialValue: asReplacement ?? true)
      _heard = State(initialValue: h)
      _written = State(initialValue: w)
    }
  }

  var body: some View {
    NavigationStack {
      Form {
        Picker("Kind", selection: $isReplacement) {
          Text("Spell exactly").tag(false)
          Text("Replace").tag(true)
        }
        .pickerStyle(.segmented)
        .listRowBackground(Color.clear)
        Section {
          if isReplacement {
            TextField("Heard", text: $heard).font(.system(size: 17))
              .textInputAutocapitalization(.never).autocorrectionDisabled()
          }
          TextField(isReplacement ? "Written" : "Word", text: $written).font(.system(size: 17))
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        Section {
          Button("Delete", role: .destructive) {
            try? dictionary.remove(item.line)
            iCloud.sync()
            dismiss()
          }
        }
      }
      .navigationTitle("Edit")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
      }
      .alert("Couldn't save that", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
        Button("OK", role: .cancel) {}
      } message: { Text(error ?? "") }
    }
    .presentationDetents([.medium])
  }

  func save() {
    do {
      guard try dictionary.edit(item.line, to: isReplacement ? .replacement(heard: heard, written: written) : .term(written)) else {
        self.error = "The original entry changed or was deleted."
        return
      }
      iCloud.sync()
      dismiss()
    } catch { self.error = error.localizedDescription }
  }
}

/// The entries split by kind, filtered by the search text and put in the chosen order.
@MainActor struct DictionaryEntries {
  let terms: [PersonalDictionary.Item]
  let replacements: [PersonalDictionary.Item]

  init(_ items: [PersonalDictionary.Item], search: String, sort: DictionarySort = .oldest) {
    let q = search.trimmingCharacters(in: .whitespaces)
    var shown = q.isEmpty ? items : items.filter { $0.line.localizedCaseInsensitiveContains(q) }
    switch sort {
    case .oldest: break
    case .newest: shown.reverse()
    case .alphabetical: shown.sort { Self.name($0).localizedStandardCompare(Self.name($1)) == .orderedAscending }
    }
    terms = shown.filter { if case .term = $0.kind { true } else { false } }
    replacements = shown.filter { if case .replacement = $0.kind { true } else { false } }
  }

  /// What A to Z sorts by: the word, or what was heard.
  static func name(_ item: PersonalDictionary.Item) -> String {
    switch item.kind {
    case .term(let t): t
    case .replacement(let h, _): h
    }
  }
}

/// The tab outlives the file editor after Back and the rows after folding a section.
struct DictionaryEdits {
  var file: (draft: String, snapshot: String)?
  var rows: [String: PersonalDictionary.Item.Kind] = [:]
  var error: String?

  /// A sync can take away a failed edit's row before Return retries it. Offer the text without
  /// overwriting the other writer's change or bringing back a deleted entry.
  func missingRows(in items: [PersonalDictionary.Item]) -> [String: String] {
    guard !rows.isEmpty else { return [:] }
    var missing = rows
    for item in items {
      missing[item.line] = nil
      if missing.isEmpty { return [:] }
    }
    return missing.mapValues { kind in
      switch kind {
      case .term(let word): word
      case .replacement(let heard, let written): "\(heard) => \(written)"
      }
    }
  }
}

/// The "…" menu: the order, the iCloud switch and Edit as text.
struct DictionaryMenu: View {
  @EnvironmentObject var iCloud: ICloudSync
  @Binding var sort: DictionarySort
  @Binding var edits: DictionaryEdits
  var body: some View {
    Menu {
      Picker(selection: $sort) {
        ForEach(DictionarySort.allCases) { Text($0.title).tag($0) }
      } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
      .pickerStyle(.menu)
      .accessibilityIdentifier("v2t.dict.sort")
      Toggle(isOn: Binding(get: { iCloud.enabled }, set: { iCloud.enabled = $0 })) { Label("Sync with iCloud", systemImage: "icloud") }
        .accessibilityIdentifier("v2t.dict.iCloud")
      NavigationLink { DictionaryTextView(edits: $edits) } label: { Label("Edit as text", systemImage: "doc.plaintext") }
    } label: { Image(systemName: "ellipsis.circle") }
    .accessibilityIdentifier("v2t.dict.menu")
  }
}

// MARK: - Rows

/// One entry as text fields that look like text: tap to edit in place; Return or leaving the field saves.
struct InlineEntryRow: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  let item: PersonalDictionary.Item
  @Binding var edits: DictionaryEdits
  @State private var saved: PersonalDictionary.Item.Kind?
  @State private var heard = ""
  @State private var written = ""
  @FocusState private var focused: Bool

  var body: some View {
    Group {
      if case .replacement = item.kind {
        HStack(spacing: 6) {
          field($heard).foregroundStyle(.secondary)
          Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary).accessibilityLabel("becomes")
          field($written)
        }
      } else {
        field($written)
      }
    }
    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
    .onAppear(perform: load)
    .onChange(of: item.line) { load() }
    .onChange(of: focused) { _, now in if !now { commit() } }
    .onDisappear { commit() }  // folding the section removes the row before its field loses focus
  }

  func field(_ text: Binding<String>) -> some View {
    TextField("", text: text)
      .font(.system(size: 16))
      .textInputAutocapitalization(.never).autocorrectionDisabled()
      .focused($focused)
      .onSubmit { commit(retry: true) }
  }

  func load() {
    switch edits.rows[item.line] ?? item.kind {
    case .term(let t): heard = ""; written = t
    case .replacement(let h, let w): heard = h; written = w
    }
  }

  func commit(retry: Bool = false) {
    let kind: PersonalDictionary.Item.Kind = if case .replacement = item.kind { .replacement(heard: heard, written: written) } else { .term(written) }
    guard kind != saved else { return }  // a successful Return can also trigger onDisappear
    guard kind != item.kind else {
      if edits.rows[item.line] != nil { edits.rows[item.line] = nil }
      return
    }
    // Losing focus or folding the section after a failed Return must not raise the alert again.
    guard retry || edits.rows[item.line] != kind else { return }
    do {
      guard try dictionary.edit(item.line, to: kind) else {
        edits.rows[item.line] = kind
        return
      }
      saved = kind
      edits.rows[item.line] = nil
      iCloud.sync()
    } catch {
      edits.rows[item.line] = kind
      edits.error = (error as? PersonalDictionary.EntryError)?.errorDescription ?? "Your edit is still in the field. Press Return to try again."
    }
  }
}

/// The dictionary file as text, for pasting a list from the Mac app.
struct DictionaryTextView: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  @Binding var edits: DictionaryEdits
  @State private var draft = ""
  @State private var snapshot = ""
  var body: some View {
    TextEditor(text: $draft)
      .font(.body.monospaced())
      .padding(.horizontal, 8)
      .navigationTitle("Dictionary file")
      .onAppear {
        dictionary.reload()
        draft = edits.file?.draft ?? dictionary.text
        snapshot = edits.file?.snapshot ?? dictionary.text
      }
      .onDisappear {
        guard draft != snapshot else { edits.file = nil; return }
        do {
          try dictionary.saveEdit(draft, from: snapshot)
          edits.file = nil
          iCloud.sync()
        } catch {
          edits.file = (draft, snapshot)
          edits.error = "Open Edit as text to try again. Your changes are still there."
        }
      }
  }
}

/// Under Spell exactly while dictations are not tidied: its words go to the model that tidies, and nowhere else.
private struct TermsNeedCleanup: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var localCleanup: LocalCleanupService
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  var body: some View {
    if !cleanup || localCleanup.cleanup(for: dictation.recommendation) == .dictionaryOnly {
      Text("Dictation spells these only with Tidy punctuation on.").accessibilityIdentifier("v2t.dict.termsNeedCleanup")
    }
  }
}
