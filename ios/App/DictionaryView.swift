import SwiftUI

/// The Dictionary tab: whether it syncs through iCloud first, then one field that adds a word or a
/// `heard => written` replacement, then the entries, each editable where it stands. Same file and format as the
/// Mac app; "Edit as text" opens the file itself.
struct DictionaryView: View {
  /// The look being chosen (A list, B chips, C text); set by V2T_DICT_LAYOUT or the toolbar menu in debug builds.
  @AppStorage("dictionaryLayout") private var layout = "A"

  var body: some View {
    switch layout {
    case "B": DictionaryChips(layout: $layout)
    case "C": DictionaryText(layout: $layout)
    default: DictionaryList(layout: $layout)
    }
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
    switch status {
    case .off:
      return .init(symbol: "icloud.slash", title: "iCloud sync off", detail: "Only on this \(device)", action: .turnOn)
    case .waitingForICloud:
      return .init(symbol: "icloud", title: "Waiting for iCloud", detail: "Sign in to iCloud in Settings", action: nil)
    case .tooLarge(let bytes):
      return .init(symbol: "exclamationmark.icloud", title: "Not synced",
                   detail: "An entry takes \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)), over iCloud's 1 MB",
                   action: nil)
    case .failed(let reason):
      return .init(symbol: "exclamationmark.icloud", title: "Not synced", detail: reason, action: .retry)
    case .synced:
      if syncing { return .init(symbol: "arrow.triangle.2.circlepath.icloud", title: "Syncing…", detail: "With your Mac, iPhone and iPad", action: nil) }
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

/// The iCloud switch, kept on the "…" menu once sync is on.
struct ICloudMenuToggle: View {
  @EnvironmentObject var iCloud: ICloudSync
  var body: some View {
    Toggle(isOn: Binding(get: { iCloud.enabled }, set: { iCloud.enabled = $0 })) { Label("Sync with iCloud", systemImage: "icloud") }
      .accessibilityIdentifier("v2t.dict.iCloud")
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
      try dictionary.edit(item.line, to: isReplacement ? .replacement(heard: heard, written: written) : .term(written))
      iCloud.sync()
      dismiss()
    } catch { self.error = error.localizedDescription }
  }
}

/// The entries split by kind and filtered by the search text.
@MainActor struct DictionaryEntries {
  let terms: [PersonalDictionary.Item]
  let replacements: [PersonalDictionary.Item]

  init(_ items: [PersonalDictionary.Item], search: String) {
    let q = search.trimmingCharacters(in: .whitespaces)
    let shown = q.isEmpty ? items : items.filter { $0.line.localizedCaseInsensitiveContains(q) }
    terms = shown.filter { if case .term = $0.kind { true } else { false } }
    replacements = shown.filter { if case .replacement = $0.kind { true } else { false } }
  }
}

/// The "…" menu: the iCloud switch, Edit as text, and (debug builds) the look being chosen.
struct DictionaryMenu: View {
  @Binding var layout: String
  var learning = false
  var body: some View {
    Menu {
      ICloudMenuToggle()
      NavigationLink { DictionaryTextView() } label: { Label("Edit as text", systemImage: "doc.plaintext") }
      #if DEBUG
      Picker("Look", selection: $layout) {
        Text("A · List").tag("A")
        Text("B · Chips").tag("B")
        Text("C · Text").tag("C")
      }
      #endif
    } label: { Image(systemName: "ellipsis.circle") }
    .accessibilityIdentifier("v2t.dict.menu")
  }
}

extension View {
  func dictionaryAlert(_ error: Binding<String?>) -> some View {
    alert("Couldn't add that", isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })) {
      Button("OK", role: .cancel) {}
    } message: { Text(error.wrappedValue ?? "") }
  }

  /// Reloads on appear and on return from another app, where the keyboard may have added a word.
  func reloadsDictionary(_ dictionary: PersonalDictionary, _ scenePhase: ScenePhase) -> some View {
    onAppear { dictionary.reload() }
      .onChange(of: scenePhase) { _, phase in if phase == .active { dictionary.reload() } }
  }
}

// MARK: - A: compact list, each row editable in place

struct DictionaryList: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  @Environment(\.scenePhase) private var scenePhase
  @Binding var layout: String
  @State private var search = ""
  @State private var error: String?
  @State private var editing: PersonalDictionary.Item?
  @State private var moving: PersonalDictionary.Item?

  var body: some View {
    let e = DictionaryEntries(dictionary.items, search: search)
    List {
      Section {
        ICloudBanner()
        DictionaryAddField(error: $error)
      }
      Section("Spell exactly · \(e.terms.count)") {
        ForEach(e.terms) { item in
          InlineEntryRow(item: item, error: $error)
            .swipeActions(edge: .leading) { Button("Replace…") { moving = item }.tint(.indigo) }
        }
        .onDelete { remove($0, from: e.terms) }
      }
      Section("Replace · \(e.replacements.count)") {
        ForEach(e.replacements) { item in
          InlineEntryRow(item: item, error: $error)
            .swipeActions(edge: .leading) { Button("Spell…") { moving = item }.tint(.indigo) }
        }
        .onDelete { remove($0, from: e.replacements) }
      }
      Section("Suggestions") { PersonalLearningRows() }
    }
    .environment(\.defaultMinListRowHeight, 26)
    .listSectionSpacing(.compact)
    .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
    .navigationTitle("Dictionary")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { ToolbarItem(placement: .topBarTrailing) { DictionaryMenu(layout: $layout) } }
    .sheet(item: $moving) { item in
      let isTerm = if case .term = item.kind { true } else { false }
      DictionaryEntryEditor(item: item, asReplacement: isTerm)
    }
    .reloadsDictionary(dictionary, scenePhase)
    .dictionaryAlert($error)
  }

  func remove(_ offsets: IndexSet, from items: [PersonalDictionary.Item]) {
    for i in offsets { try? dictionary.remove(items[i].line) }
    iCloud.sync()
  }
}

/// One entry as text fields that look like text: tap to edit in place; Return or leaving the field saves.
struct InlineEntryRow: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  let item: PersonalDictionary.Item
  @Binding var error: String?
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
  }

  func field(_ text: Binding<String>) -> some View {
    TextField("", text: text)
      .font(.system(size: 16))
      .textInputAutocapitalization(.never).autocorrectionDisabled()
      .focused($focused)
      .onSubmit(commit)
  }

  func load() {
    switch item.kind {
    case .term(let t): heard = ""; written = t
    case .replacement(let h, let w): heard = h; written = w
    }
  }

  func commit() {
    let kind: PersonalDictionary.Item.Kind = if case .replacement = item.kind { .replacement(heard: heard, written: written) } else { .term(written) }
    guard kind != item.kind else { return }
    do { try dictionary.edit(item.line, to: kind); iCloud.sync() } catch {
      self.error = error.localizedDescription
      load()
    }
  }
}

// MARK: - B: chips that wrap, tap one to edit

struct DictionaryChips: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  @Environment(\.scenePhase) private var scenePhase
  @Binding var layout: String
  @State private var search = ""
  @State private var error: String?
  @State private var editing: PersonalDictionary.Item?
  @State private var showsICloud = false

  var body: some View {
    let e = DictionaryEntries(dictionary.items, search: search)
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        DictionaryAddField(error: $error)
          .padding(.horizontal, 14).padding(.vertical, 10)
          .background(.background.secondary, in: .rect(cornerRadius: 12))
        header("Spell exactly", e.terms.count)
        ChipFlow(spacing: 6) {
          ForEach(e.terms) { item in chip(item) }
        }
        header("Replace", e.replacements.count)
        ChipFlow(spacing: 6) {
          ForEach(e.replacements) { item in chip(item) }
        }
      }
      .padding(.horizontal)
      .padding(.bottom, 24)
    }
    .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
    .navigationTitle("Dictionary")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarLeading) { ICloudPill(shows: $showsICloud) }
      ToolbarItem(placement: .topBarTrailing) { DictionaryMenu(layout: $layout) }
    }
    .sheet(item: $editing) { DictionaryEntryEditor(item: $0) }
    .reloadsDictionary(dictionary, scenePhase)
    .dictionaryAlert($error)
  }

  func header(_ title: String, _ count: Int) -> some View {
    Text("\(title) · \(count)").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
  }

  func chip(_ item: PersonalDictionary.Item) -> some View {
    Button { editing = item } label: {
      Group {
        switch item.kind {
        case .term(let t): Text(t)
        case .replacement(let h, let w): Text("\(Text(h).foregroundStyle(.secondary)) \(Image(systemName: "arrow.right")) \(w)")
        }
      }
      .font(.subheadline)
      .lineLimit(1)
      .padding(.horizontal, 10).padding(.vertical, 6)
      .background(.background.secondary, in: .capsule)
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button("Edit") { editing = item }
      Button("Delete", role: .destructive) { try? dictionary.remove(item.line); iCloud.sync() }
    }
  }
}

/// The iCloud state as a small capsule in the bar; tapping it shows the full line and the switch.
struct ICloudPill: View {
  @EnvironmentObject var iCloud: ICloudSync
  @Binding var shows: Bool

  var body: some View {
    let s = ICloudSummary.of(iCloud.status, syncing: iCloud.syncing, lastSynced: iCloud.lastSynced, device: UIDevice.current.model)
    Button { shows = true } label: {
      HStack(spacing: 5) {
        Image(systemName: s.symbol)
        Text(s.action == .turnOn ? "iCloud off" : s.title == "Synced with iCloud" ? "Synced" : s.title)
      }
      .font(.footnote.weight(.semibold))
      .fixedSize()
    }
    .accessibilityIdentifier("v2t.dict.iCloudPill")
    .popover(isPresented: $shows) {
      VStack(alignment: .leading, spacing: 12) {
        ICloudBanner()
        ICloudMenuToggle()
      }
      .padding()
      .frame(minWidth: 300)
      .presentationCompactAdaptation(.popover)
    }
  }
}

/// Lays its children out left to right, wrapping to a new line when the next does not fit.
struct ChipFlow: Layout {
  var spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let rows = arrange(width: proposal.width ?? .infinity, subviews)
    return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for row in arrange(width: bounds.width, subviews) {
      var x = bounds.minX
      for i in row.indices {
        let size = subviews[i].sizeThatFits(.init(width: bounds.width, height: nil))
        subviews[i].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: .init(width: min(size.width, bounds.width), height: size.height))
        x += size.width + spacing
      }
    }
  }

  private struct Row { var indices: [Int] = []; var y: CGFloat = 0; var width: CGFloat = 0; var height: CGFloat = 0 }

  private func arrange(width: CGFloat, _ subviews: Subviews) -> [Row] {
    var rows: [Row] = [Row()]
    for i in subviews.indices {
      let size = subviews[i].sizeThatFits(.init(width: width, height: nil))
      if !rows[rows.count - 1].indices.isEmpty, rows[rows.count - 1].width + spacing + size.width > width {
        let last = rows[rows.count - 1]
        rows.append(Row(y: last.y + last.height + spacing))
      }
      let gap = rows[rows.count - 1].indices.isEmpty ? 0 : spacing
      rows[rows.count - 1].indices.append(i)
      rows[rows.count - 1].width += gap + min(size.width, width)
      rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
    }
    return rows
  }
}

// MARK: - C: the file itself, edited as text

struct DictionaryText: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  @Environment(\.scenePhase) private var scenePhase
  @Binding var layout: String
  @State private var draft = ""
  @State private var snapshot = ""
  /// The header comment the file starts with, kept off screen and put back on save.
  @State private var header = ""
  @State private var error: String?

  var body: some View {
    VStack(spacing: 0) {
      ICloudBanner().padding(.horizontal).padding(.vertical, 10)
      Divider()
      DictionaryAddField(error: $error).padding(.horizontal).padding(.vertical, 10)
      Divider()
      TextEditor(text: $draft)
        .font(.system(size: 16, design: .monospaced))
        .padding(.horizontal, 12)
        .accessibilityIdentifier("v2t.dict.text")
    }
    .navigationTitle("Dictionary")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          ICloudMenuToggle()
          #if DEBUG
          Picker("Look", selection: $layout) {
            Text("A · List").tag("A")
            Text("B · Chips").tag("B")
            Text("C · Text").tag("C")
          }
          #endif
        } label: { Image(systemName: "ellipsis.circle") }
      }
    }
    .onAppear { dictionary.reload(); show(dictionary.text) }
    .onChange(of: dictionary.text) { _, t in if draft == snapshot { show(t) } }
    .onDisappear(perform: save)
    .onChange(of: scenePhase) { _, phase in if phase != .active { save() } }
    .dictionaryAlert($error)
  }

  /// Shows the file without the comment block it starts with (the Mac's and the app's headers differ).
  func show(_ text: String) {
    var end = text.startIndex
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      let t = line.trimmingCharacters(in: .whitespaces)
      guard t.isEmpty || t.hasPrefix("#") else { break }
      end = text.index(line.endIndex, offsetBy: line.endIndex < text.endIndex ? 1 : 0)
    }
    header = String(text[..<end])
    draft = String(text[end...])
    snapshot = draft
  }

  func save() {
    guard draft != snapshot else { return }
    try? dictionary.saveEdit(header + draft, from: header + snapshot)
    snapshot = draft
    iCloud.sync()
  }
}

/// The dictionary file as text, for pasting a list from the Mac app.
struct DictionaryTextView: View {
  @EnvironmentObject var dictionary: PersonalDictionary
  @EnvironmentObject var iCloud: ICloudSync
  @State private var draft = ""
  @State private var snapshot = ""
  var body: some View {
    TextEditor(text: $draft)
      .font(.body.monospaced())
      .padding(.horizontal, 8)
      .navigationTitle("Dictionary file")
      .onAppear { dictionary.reload(); draft = dictionary.text; snapshot = draft }
      .onDisappear { try? dictionary.saveEdit(draft, from: snapshot); iCloud.sync() }
  }
}
