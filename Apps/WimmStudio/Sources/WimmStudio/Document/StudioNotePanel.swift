import AppKit
import SwiftUI
import WimmDomain
import WimmInfrastructure
import WimmDocumentUI

/// One whole note in three rows, each about one thing — the note (when, from where,
/// Finder, trash), its recording, and its text (which text is shown, copy, edit) — and,
/// at the bottom, the document paragraph that cites it. `embedded`: it is the open row
/// of the note list, so it has no scroll of its own and takes the height of its content;
/// there it keeps the row's three columns (`StudioNoteListLayout`) and its text
/// continues the row's preview in the same size, so opening adds below and beside
/// what the row showed instead of replacing it.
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
        Group {
            if embedded { listBody } else { panelBody }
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

    private var panelBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            noteRow
            Divider()
            if let content {
                if let audio = content.audioURL {
                    StudioNoteAudioPlayer(url: audio, playback: playback)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                    Divider()
                }
                textRow(content)
                Divider()
                ScrollView { reading(content) }
                if let citation {
                    Divider()
                    citationRow(citation)
                }
            } else if let error {
                ContentUnavailableView("Не удалось открыть заметку", systemImage: "doc.badge.ellipsis", description: Text(error))
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
    }

    /// The shown text (or the editor) on the reading measure.
    private func reading(_ content: StudioNoteContent) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            shownText(content)
        }
        .frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 24)
    }

    /// The selected text, or the editor in its place, and a failed save's message.
    @ViewBuilder
    private func shownText(_ content: StudioNoteContent) -> some View {
        if isEditing {
            TextEditor(text: $draft)
                .font(.system(size: embedded ? StudioNoteListLayout.textSize : 16, design: .monospaced))
                // In the list the editor scrolls inside a bounded box.
                .frame(minHeight: embedded ? 240 : 360, maxHeight: embedded ? 620 : nil)
                .padding(embedded ? 6 : 8)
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
                .foregroundStyle(.red).font(embedded ? .system(size: 12) : .callout).textSelection(.enabled)
        }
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

    // MARK: Open in the list

    private typealias Layout = StudioNoteListLayout

    /// The row's three columns, grown: under the kind glyph fold, the device and
    /// the cloud; in the middle the whole text, the recording and the texts with the
    /// neighbours; under the time the actions, in three groups — the shown text
    /// (copy, edit), where to go (the document's paragraph, Finder), the trash.
    private var listBody: some View {
        let controls = listControls ?? StudioOpenNoteControls()
        return HStack(alignment: .top, spacing: Layout.spacing) {
            listGlyphColumn(controls)
                .frame(width: Layout.glyphColumn)
            VStack(alignment: .leading, spacing: 12) {
                if let content {
                    shownText(content)
                        .foregroundStyle(Layout.textColor)
                    if let audio = content.audioURL {
                        StudioNoteAudioPlayer(url: audio, playback: playback).controlSize(.small)
                    }
                } else if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    // Loading: the row's own preview stays until the text replaces it.
                    Text(StudioNoteLabel.listPreview(entry.studioTitle, headLength: entry.headLength))
                        .font(.system(size: Layout.textSize))
                        .lineSpacing(Layout.lineSpacing)
                        .foregroundStyle(Layout.textColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                listFootLine(controls)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            listActionColumn
                .frame(width: Layout.gutter, alignment: .trailing)
        }
        .buttonStyle(.borderless)
        .padding(.leading, Layout.leading).padding(.trailing, Layout.trailing)
        .padding(.top, Layout.top).padding(.bottom, 12)
    }

    private func listGlyphColumn(_ controls: StudioOpenNoteControls) -> some View {
        VStack(spacing: 4) {
            Layout.kindGlyph(entry.contentKind)
            headButton("chevron.up", "Свернуть заметку", help: "Свернуть заметку (Esc)", action: controls.fold)
            if let origin = content?.note.origin, !origin.isEmpty {
                Image(systemName: Self.deviceSymbol(origin: origin))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .frame(height: 16)
                    .padding(.top, 4)
                    .help("Записано: \(origin)")
                    .accessibilityLabel("Записано: \(origin)")
            }
            if let cloud = controls.cloud, cloud != .inCloud {
                Image(systemName: cloud.systemImage)
                    .font(.system(size: 10))
                    .foregroundStyle(cloud.studioStyle)
                    .frame(height: 16)
                    .help(cloud.title)
                    .accessibilityLabel(cloud.title)
            }
        }
    }

    /// The device the note's origin names (platform and device, then the microphone).
    /// Studio's recordings carry only the microphone («MacBook Air Microphone»); a headset
    /// alone gets headphones; anything else a neutral mark. The words are the tooltip.
    static func deviceSymbol(origin: String) -> String {
        if origin.hasPrefix("iPhone") { return "iphone" }
        if origin.hasPrefix("iPad") { return "ipad" }
        if origin.hasPrefix("macOS") || origin.contains("Mac") { return "laptopcomputer" }
        if ["AirPods", "Headphones", "Buds", "Headset"].contains(where: origin.contains) { return "headphones" }
        return "info.circle"
    }

    private var listActionColumn: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Layout.time(entry.absoluteDate)
                .padding(.top, 2).padding(.bottom, 4)
            if let content, !isEditing {
                textActions(content)
                if selectedText(content) != nil || (!isInTrash && content.editsBody(tabID: selectedTabID)) {
                    Color.clear.frame(width: 1, height: 6)
                }
            }
            if let citation {
                headButton("doc.text", "Место в документе", help: "Показать абзац документа, где цитируется заметка", alignment: .trailing) {
                    panels.reveal(blockID: citation.blockID)
                }
                .foregroundStyle(Color.accentColor)
                .disabled(isBusy)
            }
            headButton("folder", "Показать в Finder", alignment: .trailing) { NSWorkspace.shared.activateFileViewerSelecting([entry.fileURL]) }
            Color.clear.frame(width: 1, height: 6)
            if isInTrash {
                if onRestore != nil {
                    headButton("arrow.uturn.backward", "Восстановить",
                               help: "Вернуть заметку в библиотеку; на других устройствах она тоже вернётся",
                               alignment: .trailing) { restore() }
                        .disabled(isBusy)
                }
            } else if onTrash != nil {
                headButton("trash", "В корзину", alignment: .trailing) { confirmsTrash = true }.disabled(isBusy)
            }
        }
    }

    /// Under the text: which text is shown (11 pt links) and the neighbours; while
    /// editing, the save state and «Готово».
    private func listFootLine(_ controls: StudioOpenNoteControls) -> some View {
        HStack(spacing: 10) {
            if isEditing {
                switch saveStatus {
                case .saving: Text("Сохраняю…").foregroundStyle(.secondary)
                case .saved: Text("Сохранено").foregroundStyle(.secondary)
                case .idle: EmptyView()
                }
                Spacer(minLength: 8)
                Button("Готово") { finishEditing() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut("s", modifiers: .command).disabled(isSaving)
                // Escape leaves the editor the same way; the text is already saved.
                Button("") { finishEditing() }.keyboardShortcut(.cancelAction).disabled(isSaving).hidden()
            } else {
                if let content, content.visibleTabs.count > 1 {
                    ViewThatFits(in: .horizontal) {
                        segmentBar(content)
                        ScrollView(.horizontal, showsIndicators: false) { segmentBar(content) }
                    }
                }
                if isInTrash {
                    Text("в корзине").foregroundStyle(.secondary)
                }
                if controls.outsideFilter {
                    Text("вне фильтра").foregroundStyle(.secondary)
                        .help("Заметка открыта из другого места; фильтры списка её не показывают")
                }
                Spacer(minLength: 8)
                headButton("chevron.up", "Предыдущая заметка", help: "Предыдущая заметка (↑)") { controls.previous?() }
                    .disabled(controls.previous == nil)
                headButton("chevron.down", "Следующая заметка", help: "Следующая заметка (↓)") { controls.next?() }
                    .disabled(controls.next == nil)
            }
        }
        .font(.system(size: 11))
        .controlSize(.small)
    }

    /// `alignment`: the action column sets its glyphs flush right, under the time.
    private func headButton(_ symbol: String, _ label: String, help: String? = nil,
                            alignment: Alignment = .center, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12))
                .frame(width: 22, height: 22, alignment: alignment).contentShape(Rectangle())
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
                    } label: { actionLabel("doc.on.doc") }
                        .buttonStyle(.borderless).help("Копировать текст").accessibilityLabel("Копировать текст")
                }
                if !isInTrash, content.editsBody(tabID: selectedTabID) {
                    Button { startEditing(content) } label: { actionLabel("square.and.pencil") }
                    .buttonStyle(.borderless).help("Править текст").accessibilityLabel("Править текст")
                    .disabled(isTrashing)
                }
    }

    /// In the list an action is one of the action column's 22 pt buttons.
    @ViewBuilder
    private func actionLabel(_ symbol: String) -> some View {
        if embedded {
            Image(systemName: symbol).font(.system(size: 12))
                .frame(width: 22, height: 22, alignment: .trailing).contentShape(Rectangle())
        } else {
            Image(systemName: symbol)
        }
    }

    private func segmentBar(_ content: StudioNoteContent) -> some View {
        HStack(spacing: embedded ? 12 : 2) {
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

    @ViewBuilder
    private func segmentLabel(_ title: String, isSelected: Bool, isMenu: Bool = false) -> some View {
        if embedded {
            // In the list: quiet text links, the shown one underlined.
            HStack(spacing: 3) {
                Text(title).lineLimit(1).underline(isSelected)
                if isMenu { Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)) }
            }
            .font(.system(size: 11))
            .foregroundStyle(isSelected ? .primary : .secondary)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        } else {
            boxedSegmentLabel(title, isSelected: isSelected, isMenu: isMenu)
        }
    }

    private func boxedSegmentLabel(_ title: String, isSelected: Bool, isMenu: Bool) -> some View {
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
        let result = await Task.detached(priority: .userInitiated) {
            do { return Result<StudioNoteContent?, Error>.success(try await StudioNoteContent.load(file: file, history: history)) }
            catch { return .failure(error) }
        }.value
        guard !Task.isCancelled else { return }
        let loaded: StudioNoteContent?
        switch result {
        case .success(let read): loaded = read
        case .failure(let failure):
            log("[Notes] open failed: \((failure as? NoteReadError)?.code ?? "unreadable answer")")
            // An open note keeps the text it shows.
            error = failure.localizedDescription
            return
        }
        if !initial || isEditing || isSaving {
            // Neither a refresh nor a row that scrolls back into view interrupts an edit or blanks an open note.
            guard let loaded, !isEditing, !isSaving else { isStale = loaded != nil; return }
            content = loaded
            error = nil
            let wanted = select ?? selectedTabID
            selectedTabID = loaded.visibleTabs.contains { $0.id == wanted } ? wanted : loaded.initialTabID
            return
        }
        content = loaded
        selectedTabID = loaded?.initialTabID ?? "body"
        error = loaded == nil ? "Файл заметки недоступен." : nil
    }

    // MARK: Content

    @ViewBuilder
    private func tabContent(_ tab: StudioNoteContent.Tab, content: StudioNoteContent) -> some View {
        switch tab.content {
        case .body:
            formattedText(content.bodyText ?? "", empty: content.emptyBody)
        case .text(let text, let detail):
            VStack(alignment: .leading, spacing: embedded ? 8 : 16) {
                // In the list the text comes first: it continues the row's preview.
                if !embedded, !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
                if content.audioURL != nil, !tab.turns.isEmpty { turnList(tab.turns) }
                else { formattedText(text) }
                if embedded, !detail.isEmpty { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary) }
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
                    Text(turn.text).font(.system(size: embedded ? StudioNoteListLayout.textSize : 17))
                        .lineSpacing(embedded ? StudioNoteListLayout.lineSpacing : 4)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isCurrent ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.horizontal, -8)
    }

    private func formattedText(_ text: String, empty: String = "Текста пока нет") -> some View {
        Group {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(empty).foregroundStyle(.secondary)
            } else {
                MarkdownTextView(content: text, baseURL: entry.fileURL.deletingLastPathComponent(),
                                 scale: embedded ? StudioNoteListLayout.textScale : 17.0 / 14,
                                 headingsAtBodySize: embedded)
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
        draft = content.bodyText ?? ""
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
        if blank, let body = content?.bodyText, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            confirmsEmptySave = true
        } else {
            finishEditing()
        }
    }

    private func flushDraft() {
        autosave?.cancel()
        guard isEditing, let content, draft != content.bodyText ?? "" else { return }
        let text = draft
        Task { _ = await persist(text) }
    }

    private func persist(_ text: String) async -> SaveOutcome {
        let previous = saveChain
        let task = Task { () -> SaveOutcome in
            _ = await previous?.value
            guard let snapshot = content else { return .failed }
            guard text != snapshot.bodyText ?? "" else { return .unchanged }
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
        return StudioNoteCitation(blockID: block.id,
                                  heading: block.under.map { plain(document.blocks[$0].shown) },
                                  excerpt: plain(block.shown))
    }

    /// Source markers are already gone (`shown`); this drops heading and bold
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
