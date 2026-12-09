import AppKit
import SwiftUI
import WimmDomain
import WimmInfrastructure
import WimmDocumentUI

/// One whole note in three rows, each about one thing — the note (when, from where,
/// Finder, trash), its recording, and its text (which text is shown, copy, edit) — and,
/// at the bottom, the document paragraph that cites it. `embedded`: it is the open row
/// of the note list, so it has no scroll of its own and takes the height of its content.
struct StudioNotePanel: View {
    let entry: StudioLibraryNote
    /// Owns the selection; a change of note while the editor is open waits for the draft.
    let panels: StudioWindowModel
    /// The personal document, for the paragraph that cites this note.
    var document: PersonalDocument? = nil
    var onSave: ((URL) -> Void)? = nil
    /// Moves the note to the library trash; the button is absent without it.
    var onTrash: ((URL) async -> Bool)? = nil
    /// A note in the library Trash: shown, never edited.
    var isInTrash = false
    /// Brings a trashed note back to the library; the button is absent without it.
    var onRestore: ((URL) async -> Bool)? = nil
    /// Shown inside the note list (`StudioNoteListView`), which scrolls it.
    var embedded = false
    /// In the list: fold, the neighbours and the filter state join the note's own head line.
    var listControls: StudioOpenNoteControls? = nil
    @State private var content: StudioNoteContent?
    @State private var selectedTabID = "body"
    @State private var selectedVersionID: UUID?
    @State private var isEditing = false
    /// «Готово» is writing the last of the draft; the editor waits for it.
    @State private var isSaving = false
    @State private var draft = ""
    @State private var autosave: Task<Void, Never>?
    /// Saves run one after another, each checked against the body the previous one left.
    @State private var saveChain: Task<SaveOutcome, Never>?
    @State private var saveStatus: SaveStatus = .idle
    /// An autosave already changed the body: leaving the editor reloads the tabs.
    @State private var savedDuringEdit = false
    @State private var error: String?
    @State private var isStale = false
    @State private var citation: StudioNoteCitation?
    @State private var confirmsTrash = false
    /// Another note was asked for while the editor holds no text.
    @State private var confirmsEmptySave = false
    @State private var isTrashing = false
    @State private var isRestoring = false
    @State private var playback = NoteAudioPlayer()
    private let history = NoteVersionStore()

    /// A pause in typing this long writes the draft.
    static let autosaveDelay: Duration = .milliseconds(800)
    private enum SaveStatus { case idle, saving, saved }
    private enum SaveOutcome { case unchanged, saved, failed }

    private var isBusy: Bool { isEditing || isSaving || isTrashing || isRestoring }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if embedded { listHead } else { noteRow; Divider() }
            if let content {
                if let audio = content.audioURL {
                    StudioNoteAudioPlayer(url: audio, playback: playback)
                        .padding(.horizontal, embedded ? 12 : 16).padding(.vertical, embedded ? 4 : 8)
                    if !embedded { Divider() }
                }
                if showsTextRow(content) { textRow(content) }
                if !embedded { Divider() }
                if embedded { reading(content) } else { ScrollView { reading(content) } }
                if let citation {
                    Divider()
                    citationRow(citation)
                }
            } else if let error {
                ContentUnavailableView("Не удалось открыть заметку", systemImage: "doc.badge.ellipsis", description: Text(error))
                    .frame(height: embedded ? 180 : nil)
            } else if embedded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).frame(height: 120)
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(maxWidth: .infinity, maxHeight: embedded ? nil : .infinity, alignment: .top)
        .background(embedded ? Color.clear : Color(nsColor: .windowBackgroundColor))
        .onChange(of: isEditing || isSaving) { _, busy in
            if !busy, isStale { Task { await load(initial: false) } }
            // Last: with the editor closed, a waiting change of note applies and replaces this view.
            panels.setEditingNote(busy)
        }
        // `initial`: a note view that appears while a request waits (the window was
        // closed mid-edit and opened again) applies it instead of leaving it stuck.
        .onChange(of: panels.noteRequest?.id, initial: true) { _, id in
            if id != nil { leaveEditorForRequest() }
        }
        .task(id: entry.id) { await load(initial: true) }
        // Found off the main thread: the search reads every paragraph's sources.
        .onChange(of: document?.text, initial: true) { _, _ in
            let note = entry, document = document
            Task {
                let found = await Task.detached(priority: .utility) {
                    document.flatMap { StudioNoteCitation.find(for: note, in: $0) }
                }.value
                if note.id == entry.id { citation = found }
            }
        }
        // The editor never loses typed text: a view torn down mid-edit (the window closed)
        // still writes it, and the window model stops waiting for it. In the list a row
        // scrolled out of sight also disappears; it is still the open note, so the window
        // keeps waiting for its editor.
        .onDisappear {
            let stillOpen = embedded && panels.selectedNoteID == entry.id
            // A blank draft is only saved through «Готово» or the empty-save question,
            // never because the row scrolled away.
            if !stillOpen || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { flushDraft() }
            if isEditing || isSaving, !stillOpen { panels.setEditingNote(false) }
        }
        // A transcript that lands while the note is open (the local run after a
        // recording) must show up without reopening it.
        .onReceive(NotificationCenter.default.publisher(for: .studioNoteChanged)) { note in
            guard let files = note.object as? [URL],
                  files.contains(where: { $0.standardizedFileURL == entry.fileURL.standardizedFileURL }) else { return }
            if isEditing || isSaving { isStale = true } else { Task { await load(initial: false) } }
        }
        .confirmationDialog("Переместить заметку в корзину?", isPresented: $confirmsTrash) {
            Button("В корзину", role: .destructive) { trash() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(citation == nil
                 ? "Файлы заметки останутся в корзине библиотеки. На других устройствах заметка тоже уйдёт в корзину."
                 : "На эту заметку ссылается документ. Её файлы останутся в корзине библиотеки, на других устройствах она тоже уйдёт в корзину.")
        }
        .confirmationDialog("Сохранить заметку пустой?", isPresented: $confirmsEmptySave) {
            Button("Сохранить пустой", role: .destructive) { finishEditing() }
            Button("Продолжить правку", role: .cancel) { panels.dropNoteRequest() }
        } message: {
            Text("В редакторе нет текста. Прежний текст останется в истории заметки.")
        }
    }

    /// The shown text (or the editor) on the reading measure.
    private func reading(_ content: StudioNoteContent) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if isEditing {
                TextEditor(text: $draft)
                    .font(.system(size: embedded ? 13 : 16, design: .monospaced))
                    // In the list the editor scrolls inside a bounded box.
                    .frame(minHeight: 360, maxHeight: embedded ? 620 : nil)
                    .padding(8)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    .disabled(isSaving)
                    .onChange(of: draft) { _, _ in scheduleAutosave() }
            } else if let tab = content.visibleTabs.first(where: { $0.id == selectedTabID }) {
                tabContent(tab, content: content)
                    .id(tab.id)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).font(.callout).textSelection(.enabled)
            }
        }
        .frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, embedded ? 18 : 24).padding(.top, embedded ? 14 : 20).padding(.bottom, embedded ? 18 : 24)
    }

    // MARK: Note row

    private var noteRow: some View {
        HStack(spacing: 10) {
            Text(entry.absoluteDate.formatted(date: .long, time: .shortened)).fontWeight(.medium)
            if let origin = content?.note.origin, !origin.isEmpty {
                Text("· \(origin)").foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if isInTrash {
                Label("В корзине", systemImage: "trash").labelStyle(.titleAndIcon).foregroundStyle(.secondary)
                if onRestore != nil {
                    Button("Восстановить", systemImage: "arrow.uturn.backward") { restore() }
                        .labelStyle(.titleAndIcon)
                        .help("Вернуть заметку в библиотеку; на других устройствах она тоже вернётся")
                        .disabled(isBusy)
                }
            }
            Button { NSWorkspace.shared.activateFileViewerSelecting([entry.fileURL]) } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless).help("Показать в Finder").accessibilityLabel("Показать в Finder")
            if onTrash != nil {
                Button { confirmsTrash = true } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("В корзину").accessibilityLabel("В корзину")
                    .disabled(isBusy)
            }
        }
        .font(.callout).controlSize(.small)
        .padding(.leading, 16).padding(.trailing, 14)
        .frame(height: 40)
    }

    // MARK: Head line in the list

    /// In the list a lone text needs no row of its own: its actions sit in the head line.
    /// Several texts (live, local, by speaker, earlier runs) keep the row and its menu.
    private func showsTextRow(_ content: StudioNoteContent) -> Bool {
        !embedded || isEditing || content.visibleTabs.count > 1
    }

    /// The open note's one head line in the list: fold, kind, time and origin, the
    /// note's actions, the neighbours. The label itself is the text below.
    private var listHead: some View {
        let controls = listControls ?? StudioOpenNoteControls()
        return HStack(spacing: 6) {
            headButton("rectangle.compress.vertical", "Свернуть заметку", help: "Свернуть заметку (Esc)", action: controls.fold)
            Image(systemName: StudioNoteLabel.icon(entry.contentKind))
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(entry.absoluteDate.formatted(date: .omitted, time: .shortened))
                .monospacedDigit().fontWeight(.medium)
                .help(entry.absoluteDate.formatted(date: .long, time: .shortened))
            if let origin = content?.note.origin, !origin.isEmpty {
                Text("· \(origin)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            if controls.outsideFilter {
                Text("вне фильтра").font(.system(size: 10)).foregroundStyle(.secondary)
                    .help("Заметка открыта из другого места; фильтры списка её не показывают")
            }
            Spacer(minLength: 4)
            if isInTrash {
                Image(systemName: "trash").foregroundStyle(.secondary).help("В корзине").accessibilityLabel("В корзине")
                if onRestore != nil {
                    headButton("arrow.uturn.backward", "Восстановить",
                               help: "Вернуть заметку в библиотеку; на других устройствах она тоже вернётся") { restore() }
                        .disabled(isBusy)
                }
            }
            if let content, !showsTextRow(content) { textActions(content) }
            headButton("folder", "Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.fileURL]) }
            if onTrash != nil {
                headButton("trash", "В корзину") { confirmsTrash = true }.disabled(isBusy)
            }
            Divider().frame(height: 14)
            headButton("chevron.up", "Предыдущая заметка", help: "Предыдущая заметка (↑)") { controls.previous?() }
                .disabled(controls.previous == nil)
            headButton("chevron.down", "Следующая заметка", help: "Следующая заметка (↓)") { controls.next?() }
                .disabled(controls.next == nil)
        }
        .font(.system(size: 12))
        .buttonStyle(.borderless).controlSize(.small)
        .padding(.leading, 6).padding(.trailing, 8)
        .frame(height: 32)
    }

    private func headButton(_ symbol: String, _ label: String, help: String? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .help(help ?? label).accessibilityLabel(label)
    }

    // MARK: In the document

    /// The citing paragraph; a click scrolls the document panel to it.
    private func citationRow(_ citation: StudioNoteCitation) -> some View {
        Button { panels.reveal(blockID: citation.blockID) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("В документе").fontWeight(.semibold)
                    if let heading = citation.heading {
                        Text("· \(heading)").foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.right.circle").foregroundStyle(.secondary)
                }
                .font(.caption)
                Text(citation.excerpt).font(.callout).lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .help("Показать абзац в документе")
    }

    private func trash() {
        guard let onTrash, !isBusy else { return }
        isTrashing = true; error = nil
        playback.stop()
        Task {
            if await onTrash(entry.fileURL) { panels.closeNote() }
            else { error = "Не удалось переместить заметку в корзину." }
            isTrashing = false
        }
    }

    private func restore() {
        guard let onRestore, !isBusy else { return }
        isRestoring = true; error = nil
        playback.stop()
        Task {
            if await onRestore(entry.fileURL) { panels.closeNote() }
            else { error = "Не удалось восстановить заметку из корзины." }
            isRestoring = false
        }
    }

    // MARK: Text row

    /// Single tabs stay buttons; several texts or attachments fold into one menu named
    /// after what is shown.
    private struct Segment: Identifiable {
        let id: String
        let tabs: [StudioNoteContent.Tab]
    }

    private func segments(_ content: StudioNoteContent) -> [Segment] {
        var result: [Segment] = []
        for tab in content.visibleTabs {
            let folds = tab.group == .texts || tab.group == .attachments
            if folds, let index = result.firstIndex(where: { $0.tabs.first?.group == tab.group }) {
                result[index] = Segment(id: result[index].id, tabs: result[index].tabs + [tab])
            } else {
                result.append(Segment(id: tab.id, tabs: [tab]))
            }
        }
        return result
    }

    private func textRow(_ content: StudioNoteContent) -> some View {
        HStack(spacing: 4) {
            // In the list a lone text needs no tab name.
            if !embedded || content.visibleTabs.count > 1 {
                ViewThatFits(in: .horizontal) {
                    segmentBar(content)
                    ScrollView(.horizontal, showsIndicators: false) { segmentBar(content) }
                }
            }
            Spacer(minLength: 12)
            if isEditing {
                switch saveStatus {
                case .saving: Text("Сохраняю…").foregroundStyle(.secondary).font(.caption)
                case .saved: Text("Сохранено").foregroundStyle(.secondary).font(.caption)
                case .idle: EmptyView()
                }
                Button("Готово") { finishEditing() }
                    .keyboardShortcut("s", modifiers: .command).disabled(isSaving)
                // Escape leaves the editor the same way; the text is already saved.
                Button("") { finishEditing() }.keyboardShortcut(.cancelAction).disabled(isSaving).hidden()
            } else {
                textActions(content)
            }
        }
        .controlSize(.small)
        .padding(.leading, 12).padding(.trailing, 14).padding(.vertical, 6)
    }

    /// Copy and edit the shown text.
    @ViewBuilder
    private func textActions(_ content: StudioNoteContent) -> some View {
                if let text = selectedText(content) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless).help("Копировать текст").accessibilityLabel("Копировать текст")
                }
                if !isInTrash, content.editsBody(tabID: selectedTabID) {
                    Button { startEditing(content) } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .buttonStyle(.borderless).help("Править текст").accessibilityLabel("Править текст")
                    .disabled(isTrashing)
                }
    }

    private func segmentBar(_ content: StudioNoteContent) -> some View {
        HStack(spacing: 2) {
            ForEach(segments(content)) { segment in
                let isSelected = segment.tabs.contains { $0.id == selectedTabID }
                if segment.tabs.count == 1, let tab = segment.tabs.first {
                    Button { selectedTabID = tab.id } label: { segmentLabel(tab.title, isSelected: isSelected) }
                        .buttonStyle(.plain).fixedSize()
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                } else {
                    Menu {
                        ForEach(segment.tabs) { tab in
                            Button { selectedTabID = tab.id } label: {
                                if tab.id == selectedTabID { Label(tab.title, systemImage: "checkmark") }
                                else { Text(tab.title) }
                            }
                        }
                    } label: {
                        segmentLabel(menuTitle(segment, content: content), isSelected: isSelected, isMenu: true)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .disabled(isBusy)
    }

    /// The texts menu is named after the text on screen; while another section is open it
    /// names the text the note is built from.
    private func menuTitle(_ segment: Segment, content: StudioNoteContent) -> String {
        guard segment.tabs.first?.group == .texts else { return "Вложения" }
        let shown = segment.tabs.first { $0.id == selectedTabID }
            ?? segment.tabs.first { $0.id == content.bodyTwinID }
            ?? segment.tabs.first { $0.id == content.currentTextTabID }
        return (shown ?? segment.tabs[0]).title
    }

    private func segmentLabel(_ title: String, isSelected: Bool, isMenu: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(title).lineLimit(1)
            if isMenu { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }
        }
        .font(.callout)
        .foregroundStyle(isSelected ? .primary : .secondary)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(isSelected ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    // MARK: Loading

    private func load(initial: Bool, select: String? = nil) async {
        isStale = false
        let file = entry.fileURL
        let history = history
        let loaded = await Task.detached(priority: .userInitiated) { () -> StudioNoteContent? in
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            return await StudioNoteContent.load(file: file, history: history)
        }.value
        guard !Task.isCancelled else { return }
        if !initial {
            // A refresh never interrupts an edit or blanks an open note.
            guard let loaded, !isEditing, !isSaving else { isStale = loaded != nil; return }
            content = loaded
            let wanted = select ?? selectedTabID
            selectedTabID = loaded.visibleTabs.contains { $0.id == wanted } ? wanted : loaded.initialTabID
            return
        }
        content = loaded
        selectedTabID = loaded?.initialTabID ?? "body"
        if loaded == nil { error = "Файл заметки недоступен." }
    }

    // MARK: Content

    @ViewBuilder
    private func tabContent(_ tab: StudioNoteContent.Tab, content: StudioNoteContent) -> some View {
        switch tab.content {
        case .body:
            formattedText(content.bodyText)
        case .text(let text, let detail):
            VStack(alignment: .leading, spacing: 16) {
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
                if content.audioURL != nil, !tab.turns.isEmpty { turnList(tab.turns) }
                else { formattedText(text) }
            }
        case .source(let url):
            StudioNoteSourceView(url: url)
        case .history:
            VStack(alignment: .leading, spacing: 18) {
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack {
                        ForEach(content.versions.reversed()) { version in
                            Button {
                                selectedVersionID = version.id
                            } label: {
                                Text("\(version.savedAt.formatted(date: .abbreviated, time: .shortened)) · \(versionLabel(version))")
                                    .padding(7)
                                    .background(selectedVersion(content)?.id == version.id ? Color.primary.opacity(0.07) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain)
                        }
                    }.padding(.bottom, 6)
                }
                Text("История текста заметки · только чтение").font(.caption).foregroundStyle(.secondary)
                if let version = selectedVersion(content) { formattedText(version.text) }
            }
        }
    }

    /// Each turn's time seeks the recording; the turn being played is marked.
    private func turnList(_ turns: [StudioNoteContent.Tab.Turn]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(turns) { turn in
                let isCurrent = playback.isReady && playback.position > 0
                    && playback.position >= turn.start && playback.position < turn.end
                VStack(alignment: .leading, spacing: 3) {
                    Button { playback.seek(to: turn.start, play: true) } label: {
                        Text("\(StudioNoteAudioPlayer.time(turn.start)) · \(turn.label)")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).disabled(!playback.isReady)
                    .help("Слушать с этого места").accessibilityHint("Слушать с этого места")
                    Text(turn.text).font(.system(size: embedded ? 13 : 17)).lineSpacing(4)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isCurrent ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.horizontal, -8)
    }

    private func formattedText(_ text: String) -> some View {
        Group {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Текста пока нет").foregroundStyle(.secondary)
            } else {
                MarkdownTextView(content: text, baseURL: entry.fileURL.deletingLastPathComponent(), scale: embedded ? 13.0 / 14 : 17.0 / 14)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func selectedVersion(_ content: StudioNoteContent) -> NoteVersion? {
        content.versions.first { $0.id == selectedVersionID } ?? content.versions.last
    }

    private func versionLabel(_ version: NoteVersion) -> String {
        switch version.source {
        case .baseline: "До правки"
        case .manual: "Правка"
        case .restored: "Восстановлено"
        }
    }

    private func selectedText(_ content: StudioNoteContent) -> String? {
        guard let tab = content.visibleTabs.first(where: { $0.id == selectedTabID }) else { return nil }
        switch tab.content {
        case .body: return content.bodyText
        case .text(let text, _): return text
        case .history: return selectedVersion(content)?.text
        case .source: return nil
        }
    }

    // MARK: Editing

    private func startEditing(_ content: StudioNoteContent) {
        draft = content.bodyText
        error = nil
        saveStatus = .idle
        savedDuringEdit = false
        isEditing = true
    }

    private func scheduleAutosave() {
        guard isEditing, !isSaving else { return }
        autosave?.cancel()
        autosave = Task {
            try? await Task.sleep(for: Self.autosaveDelay)
            guard !Task.isCancelled, isEditing, !isSaving else { return }
            // A cleared editor is usually a rewrite in progress; only «Готово» saves it empty.
            guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            _ = await persist(draft)
        }
    }

    /// «Готово», ⌘S and Escape: write what is left and leave the editor.
    private func finishEditing() {
        guard isEditing, !isSaving else { return }
        autosave?.cancel()
        isSaving = true
        let text = draft
        Task {
            let outcome = await persist(text)
            isSaving = false
            // A failed save keeps the editor open, and the note asked for meanwhile is not opened.
            guard outcome != .failed else { panels.dropNoteRequest(); return }
            isEditing = false
            saveStatus = .idle
            // The edit gives the note a text of its own, next to the transcript it came from.
            if outcome == .saved || savedDuringEdit { await load(initial: false, select: "body") }
        }
    }

    /// Another note (or hiding the panel) was asked for: the editor closes the way «Готово»
    /// closes it, and the window model applies the request once it has. An empty editor asks.
    private func leaveEditorForRequest() {
        guard isEditing, !isSaving else {
            // Not editing: apply now. A save in flight applies it when it ends.
            if !isSaving { panels.setEditingNote(false) }
            return
        }
        let blank = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if blank, let content, !content.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            confirmsEmptySave = true
        } else {
            finishEditing()
        }
    }

    private func flushDraft() {
        autosave?.cancel()
        guard isEditing, let content, draft != content.bodyText else { return }
        let text = draft
        Task { _ = await persist(text) }
    }

    private func persist(_ text: String) async -> SaveOutcome {
        let previous = saveChain
        let task = Task { () -> SaveOutcome in
            _ = await previous?.value
            guard let snapshot = content else { return .failed }
            guard text != snapshot.bodyText else { return .unchanged }
            saveStatus = .saving
            do {
                let history = history
                let versions = try await Task.detached(priority: .userInitiated) {
                    try await StudioNoteWriter.save(text, content: snapshot, history: history)
                }.value
                content = snapshot.saved(text, versions: versions)
                savedDuringEdit = true
                saveStatus = .saved
                error = nil
                onSave?(entry.fileURL)
                return .saved
            } catch {
                saveStatus = .idle
                self.error = error.localizedDescription
                return .failed
            }
        }
        saveChain = task
        return await task.value
    }
}

/// The document paragraph that cites a note, for the bottom of the open note.
struct StudioNoteCitation: Equatable {
    let blockID: Int
    /// The nearest heading above the paragraph.
    let heading: String?
    /// The paragraph as plain reading text, without source markers.
    let excerpt: String

    static func find(for note: StudioLibraryNote, in document: PersonalDocument) -> StudioNoteCitation? {
        guard let block = StudioTimeline.citingBlock(for: note, in: document) else { return nil }
        let heading = document.blocks[..<min(block.id, document.blocks.count)].last { block in
            if case .heading = block.kind { return true }
            return false
        }
        return StudioNoteCitation(blockID: block.id,
                                  heading: heading.map { plain(document.displayMarkdown(for: $0)) },
                                  excerpt: plain(document.displayMarkdown(for: block)))
    }

    /// Source markers are already gone (`displayMarkdown`); this drops heading and bold
    /// marks and folds the lines into one.
    static func plain(_ markdown: String) -> String {
        var text = markdown
        for pattern in ["(?m)^#+\\s*", "\\*\\*|__"] {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Notification.Name {
    /// Posted on the main thread with `[URL]` when notes were created or changed here.
    static let studioNoteChanged = Notification.Name("com.micha.wimm.studio.noteChanged")
}
