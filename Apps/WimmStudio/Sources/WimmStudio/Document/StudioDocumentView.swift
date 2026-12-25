import AppKit
import WimmDocumentUI
import SwiftUI
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// A link in the document that is neither a note nor a local file. Web and
/// mail links open at once; any other scheme (an app's URL handler, `ssh:`,
/// `x-apple…`) can start something on this Mac, so it is shown first and
/// opens only after the user says so.
enum StudioExternalLink {
    static let directSchemes: Set<String> = ["http", "https", "mailto"]

    static func opensWithoutAsking(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return directSchemes.contains(scheme)
    }

    @MainActor
    static func open(_ url: URL) {
        if opensWithoutAsking(url) {
            NSWorkspace.shared.open(url)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Открыть ссылку?"
        alert.informativeText = "Ссылка ведёт не на сайт и не на почту и может запустить другое приложение:\n\n\(url.absoluteString)"
        alert.addButton(withTitle: "Отмена")
        alert.addButton(withTitle: "Открыть")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.open(url)
        }
    }
}

struct StudioDocumentNode: Identifiable {
    let block: PersonalDocument.Block
    var children: [StudioDocumentNode] = []
    var id: Int { block.id }

    static func tree(_ document: PersonalDocument) -> [StudioDocumentNode] {
        let visible = document.blocks.filter {
            if case .hidden = $0.kind { return false }
            return true
        }
        var idx = 0
        func parse(until level: Int) -> [StudioDocumentNode] {
            var nodes: [StudioDocumentNode] = []
            while idx < visible.count {
                let block = visible[idx]
                if case .heading(let next) = block.kind, next <= level { break }
                idx += 1
                var node = StudioDocumentNode(block: block)
                if case .heading(let next) = block.kind {
                    node.children = parse(until: next)
                }
                nodes.append(node)
            }
            return nodes
        }
        return parse(until: 0)
    }
}

struct StudioDocumentView: View {
    @Bindable var model: DocumentModel
    let capture: CaptureSession
    let recentNotes: RecentNotes
    var cloudSync: StudioCloudSync? = nil
    /// Opens notes and receives block reveals from the other panels.
    let panels: StudioWindowModel

    @AppStorage("WimmStudio.textScale") private var textScale = 1.0
    @AppStorage("WimmStudio.showsResolved") private var showsResolved = false

    private var inbox: StudioInboxModel { panels.inbox }
    @State private var expandedChangeBlocks: Set<Int> = []
    @State private var expandedQuestionBlocks: Set<Int> = []
    /// The kind of pass edit to scroll to once the comparison with the pass's copy is ready.
    @State private var passReveal: StudioInbox.Change.Kind?
    @State private var changedHeadings: Set<Int> = []

    @State private var speech = PersonalDocumentSpeech(synthesizer: NeuralPersonalDocumentSpeechSynthesizer())
    @State private var showsReader = false
    @GestureState private var pinch: CGFloat = 1
    @State private var expanded: Set<Int> = []
    @State private var didSeedExpansion = false
    @State private var editingBlockID: Int?
    /// The end of a save closes the editor and numbers the paragraphs anew: nothing is typed or opened until then.
    @State private var isSavingEdit = false
    @State private var editDraft = ""
    @State private var revealBlockID: Int?
    @State private var highlightedBlockID: Int?
    @State private var focusedThreadID: String?
    @FocusState private var isEditorFocused: Bool
    /// Only the notes cited or embedded in this document, updated by
    /// `StudioDocumentNotesObserver` so unrelated library updates (every new
    /// recording / transcription) never invalidate `StudioDocumentView`.
    @State private var citedNotes = StudioDocumentCitedNotes.empty

    private var scale: CGFloat { CGFloat(PersonalDocumentZoom.clamped(textScale * Double(pinch))) }

    var body: some View {
        mainColumn
        .background {
            StudioDocumentNotesObserver(
                recentNotes: recentNotes,
                document: model.document,
                baseURL: model.fileURL?.deletingLastPathComponent(),
                citedNotes: $citedNotes
            )
        }
        .onChange(of: panels.revealBlockID, initial: true) { _, id in
            guard let id else { return }
            panels.revealBlockID = nil
            showsReader = false
            revealBlockID = id
        }
        .environment(\.openURL, OpenURLAction { url in
            guard let document = model.document else { return .systemAction }
            openLink(url, in: document)
            return .handled
        })
        .onDisappear { speech.stop() }
        .onChange(of: model.fileURL) { _, _ in
            speech.stop()
            didSeedExpansion = false
            inbox.clearWorkspace()
            revealBlockID = nil
            expandedChangeBlocks = []
            expandedQuestionBlocks = []
        }
        .onChange(of: showsReader) { _, open in if !open { speech.stop() } }
        .task {
            await model.load()
            updateInbox()
            if DocumentProfile.enabled { DocumentDiagnostics.control.documentLoaded = model.document != nil }
            if !didSeedExpansion, let doc = model.document {
                didSeedExpansion = true
                expanded = DocumentProfile.enabled ? [] : Set(doc.blocks.filter {
                    if case .heading(let lvl) = $0.kind { return lvl <= 2 }
                    return false
                }.map(\.id))
            }
        }
        .onChange(of: DocumentDiagnostics.control.expansion) { _, value in
            guard DocumentProfile.enabled, let doc = model.document else { return }
            expanded = value == 0 ? [] : Set(doc.blocks.map(\.id))
        }
        .task(id: model.commentsFileURL) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await model.reloadComments()
                inbox.reloadWorkspaceFiles()
            }
        }
        .onChange(of: model.document?.text) { _, _ in
            expandedChangeBlocks = []
            expandedQuestionBlocks = []
            updateInbox()
        }
        .onChange(of: inbox.diff) { _, _ in
            refreshChangedHeadings()
            revealPassEdit()
        }
        .onChange(of: inbox.seen) { _, _ in refreshChangedHeadings() }
        .onChange(of: inbox.isComputing) { _, computing in if !computing { revealPassEdit() } }
    }

    private var mainColumn: some View {
        VStack(spacing: 0) {
            toolbar
            DocumentCaptureStatus(capture: capture)
            if let pass = inbox.unreadPass, let document = model.document {
                Divider()
                passLine(pass, document: document)
            }
            Divider()

            if let document = model.document {
                if showsReader {
                    StudioParagraphReader(speech: speech, document: document, isPresented: $showsReader)
                } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: DocumentReadingLayout.blockSpacing * scale) {
                            if DocumentDiagnostics.reference {
                                ForEach(StudioDocumentNode.tree(document)) { node in nodeView(node, document: document) }
                            } else {
                            ForEach(visibleBlocks(in: document), id: \.block.id) { row in
                                nodeView(StudioDocumentNode(block: row.block), document: document)
                                    .padding(.leading, CGFloat(row.indentation) * DocumentReadingLayout.outlineIndent * scale)
                                    .padding(.top, headingSpacing(for: row.block) * scale)
                            }
                            }
                            let detached = visibleThreads(model.detached)
                            if !detached.isEmpty {
                                Divider().padding(.top, 12)
                                Text("Detached threads (\(detached.count))")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(detached) { thread in
                                    detachedThreadCard(thread)
                                }
                            }
                        }
                        .frame(maxWidth: DocumentReadingLayout.columnWidth * scale, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, DocumentReadingLayout.horizontalPadding)
                        .padding(.vertical, DocumentReadingLayout.verticalPadding)
                    }
                    .simultaneousGesture(MagnifyGesture()
                        .updating($pinch) { value, state, _ in state = value.magnification }
                        .onEnded { textScale = PersonalDocumentZoom.clamped(textScale * Double($0.magnification)) })
                    .onChange(of: speech.speakingBlockID) { _, id in
                        guard let id else { return }
                        reveal(blockID: id, in: document, proxy: proxy)
                    }
                    .onChange(of: DocumentDiagnostics.control.scrollToEnd) { _, value in
                        if DocumentProfile.enabled, value, let id = document.blocks.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                    .onChange(of: revealBlockID, initial: true) { _, id in
                        guard let id else { return }
                        revealBlockID = nil
                        reveal(blockID: id, in: document, proxy: proxy)
                    }
                }
                }
            } else if model.fileURL == nil {
                ContentUnavailableView {
                    Label("Personal Document", systemImage: "doc.text")
                } description: {
                    Text("Open a structured Markdown document (e.g. me_structured.md).")
                } actions: {
                    Button("Choose Document…") { model.choose() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
                if model.errorMessage == nil {
                    ProgressView()
                }
                Spacer()
            }

            if let err = model.errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(err).font(.callout)
                    Spacer()
                    Button("Reload") { Task { await model.load() } }
                }
                .padding(12)
                .background(Color.red.opacity(0.08))
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            if model.hasSecretaryWorkspace, let document = model.document {
                changesMenu(document)
            }

            Text(model.fileURL?.lastPathComponent ?? "Personal Document")
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)

            Spacer()

            if let cloudSync, cloudSync.isAvailable {
                syncButton(cloudSync)
            }

            HStack(spacing: 4) {
                Button { textScale = PersonalDocumentZoom.zoomedOut(textScale) } label: { Image(systemName: "minus") }
                    .keyboardShortcut("-", modifiers: .command)
                Button("\(Int((scale * 100).rounded()))%") { textScale = 1.0 }
                    .keyboardShortcut("0", modifiers: .command)
                    .monospacedDigit()
                    .frame(minWidth: 42)
                Button { textScale = PersonalDocumentZoom.zoomedIn(textScale) } label: { Image(systemName: "plus") }
                    .keyboardShortcut("+", modifiers: .command)
            }
            .buttonStyle(.borderless)

            if model.document != nil {
                Button {
                    showsReader.toggle()
                } label: {
                    Image(systemName: showsReader ? "book.fill" : "book.closed")
                }
                .buttonStyle(.borderless)
                .help("Читалка по абзацам: скорость и перемотка")
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            if let document = model.document, !showsReader {
                Button {
                    if speech.isSpeaking { speech.stop() } else { speech.startFromBeginning(in: document) }
                } label: { Image(systemName: speech.isSpeaking ? "stop.fill" : "speaker.wave.2") }
                .buttonStyle(.borderless).help("Читать документ вслух / остановить")
            }
            if model.hasSecretaryWorkspace {
                Menu {
                    Button("Полный проход") { model.secretary.showsPanel = true; model.runSecretary(.pass) }
                        .disabled(model.secretary.isRunning || editingBlockID != nil)
                    Button("Ответить на комментарии") { model.secretary.showsPanel = true; model.runSecretary(.comments) }
                        .disabled(model.secretary.isRunning || editingBlockID != nil)
                    Button("Открыть панель") { model.secretary.showsPanel = true }
                } label: {
                    Image(systemName: "wand.and.sparkles")
                } primaryAction: { model.secretary.showsPanel = true }
                .menuStyle(.borderlessButton).fixedSize()
            }
            commentsMenu

            Menu {
                Button("Choose Markdown File…") { model.choose() }.disabled(model.secretary.isRunning || editingBlockID != nil)
                Button("Reload") { Task { await model.load() } }
                if let url = model.fileURL {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .font(.system(size: 12))
        .padding(.horizontal, 16)
        .frame(height: DocumentReadingLayout.toolbarHeight)
    }

    private func syncButton(_ sync: StudioCloudSync) -> some View {
        Button {
            Task { await sync.syncRequested() }
        } label: {
            if sync.isSyncing {
                ProgressView().controlSize(.small).frame(width: 16, height: 16)
            } else {
                Image(systemName: sync.lastError == nil ? "arrow.triangle.2.circlepath" : "exclamationmark.icloud")
            }
        }
        .buttonStyle(.borderless)
        .help(Self.syncHelp(sync))
    }

    static func syncHelp(_ sync: StudioCloudSync) -> String {
        var text = "Синхронизировать с iPhone: сначала свежие заметки, потом остальное"
        if let error = sync.lastError {
            text += "\nОшибка: \(error)"
        } else if let at = sync.lastSyncAt {
            text += "\nПоследняя: \(at.formatted(date: .omitted, time: .shortened))"
        }
        return text
    }

    private var commentsMenu: some View {
        let open = model.threads.filter { !$0.status.isClosed }
        return Menu {
            if open.isEmpty {
                Text("No open threads")
            }
            ForEach(open) { thread in
                let label = (thread.root.reaction ?? "💬") + " " + String((thread.root.text ?? thread.root.quote ?? "").prefix(44))
                Button(label) { reveal(thread: thread) }
            }
            Divider()
            Toggle("Show resolved", isOn: $showsResolved)
            if let url = model.commentsFileURL {
                Button("Reveal threads.jsonl") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        } label: {
            Label("\(open.count)", systemImage: "text.bubble")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    /// What the 📝 markers compare against, and the mark that makes the
    /// current text the read one (the Inbox column's header, kept here).
    private func changesMenu(_ document: PersonalDocument) -> some View {
        Menu {
            Button("Всё прочитано") { inbox.markAllRead(document); inbox.markRepliesSeen() }
                .disabled(inbox.changes.isEmpty && inbox.removals.isEmpty)
            Divider()
            Section("Сравнить с") {
                ForEach(inbox.baselines) { baseline in
                    Toggle(Self.label(baseline), isOn: Binding(get: { inbox.baseline == baseline },
                                                               set: { if $0 { inbox.select(baseline, document: document) } }))
                }
            }
            if let error = inbox.errorMessage {
                Divider()
                Text(error)
            }
        } label: {
            HStack(spacing: 3) {
                if inbox.isComputing { ProgressView().controlSize(.mini) } else { Image(systemName: "pencil.line") }
                if !inbox.changes.isEmpty {
                    Text("\(inbox.changes.count)").font(.system(size: 10, weight: .semibold)).monospacedDigit()
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Правки с прошлого чтения: 📝 у абзацев. «Всё прочитано» запоминает текущий текст.")
    }

    /// The latest pass on one line while its work is unread: each number opens
    /// what is behind it, «Прочитано» is the changes menu's «Всё прочитано».
    private func passLine(_ pass: StudioInboxModel.UnreadPass, document: PersonalDocument) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
            Text(SecretaryPassText.title(pass.run)).font(.system(size: 12, weight: .medium)).lineLimit(1)
            SecretaryPassStrip(digest: pass.digest, style: .line) { pick($0, of: pass, document: document) }
            Spacer(minLength: 0)
            Button("Прочитано") { inbox.markAllRead(document); inbox.markRepliesSeen() }
                .controlSize(.small)
                .help("Запомнить текущий текст прочитанным и убрать эту строку")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.07))
    }

    private func pick(_ part: SecretaryPassPart, of pass: StudioInboxModel.UnreadPass, document: PersonalDocument) {
        if let selection = SecretaryPassText.selection(part, of: pass.run, digest: pass.digest) {
            panels.showNotes(selection)
            return
        }
        switch part {
        case .questions:
            // A question with a place opens beside its paragraph; the rest are in the secretary window.
            if let block = pass.digest.questions.lazy.compactMap({ inbox.questionBlocks[$0] }).first {
                expandedQuestionBlocks.insert(block)
                revealBlockID = block
            } else {
                model.secretary.showsPanel = true
            }
        case .changed, .added:
            passReveal = part == .changed ? .edited : .added
            if inbox.baseline != pass.backup {
                inbox.select(pass.backup, document: document)
            } else if !inbox.isComputing {
                revealPassEdit()
            }
        case .leftOut, .unfinished, .returned:
            break
        }
    }

    /// Scrolls to the first paragraph of the asked kind; a removal stands in
    /// for an edit when the pass only deleted text.
    private func revealPassEdit() {
        guard let kind = passReveal, !inbox.isComputing else { return }
        passReveal = nil
        if let change = inbox.diff.changes.first(where: { $0.kind == kind }) {
            expandedChangeBlocks.insert(change.blockID)
            revealBlockID = change.blockID
        } else if kind == .edited, let block = inbox.diff.removals.lazy.compactMap(\.nearBlockID).first {
            revealBlockID = block
        }
    }

    private static func label(_ baseline: StudioInbox.Baseline) -> String {
        let date = baseline.date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        return baseline.kind == .seen ? "прочитано \(date)" : "до прохода \(date)"
    }

    private func updateInbox() {
        guard let document = model.document, let url = model.fileURL, model.hasSecretaryWorkspace else { return }
        inbox.update(document: document, url: url)
    }

    private func refreshChangedHeadings() {
        guard let document = model.document else { changedHeadings = []; return }
        changedHeadings = inbox.headingsWithChanges(in: document)
    }

    private func reveal(thread: DocumentCommentThread) {
        if let blockID = model.threadsByBlock.first(where: { $0.value.contains { $0.id == thread.id } })?.key {
            revealBlockID = blockID
        }
        focusThread(thread.id)
    }

    private func openSource(_ id: String, in document: PersonalDocument) {
        guard let documentURL = model.fileURL else { return }
        Task { @MainActor in
            let note = await StudioQuestionSource.note(id, document: document, documentURL: documentURL,
                                                       recentNotes: recentNotes)
            guard model.fileURL == documentURL else { return }
            if let note { openNote(note) } else { inbox.errorMessage = recentNotes.errorMessage ?? "Запись \(id) не найдена в библиотеке." }
        }
    }

    private func headingSpacing(for block: PersonalDocument.Block) -> CGFloat {
        guard case .heading(let level) = block.kind else { return 0 }
        return DocumentReadingLayout.headingSpacing(level)
    }

    private func visibleBlocks(in document: PersonalDocument) -> [(block: PersonalDocument.Block, indentation: Int)] {
        let levels: [Int?] = document.blocks.map {
            switch $0.kind {
            case .heading(let level): return level
            case .hidden: return -1
            case .body: return nil
            }
        }
        let indentation = DocumentOutline.indentationLevels(levels: levels)
        return DocumentOutline.visibleIndices(levels: levels, expanded: expanded, ids: document.blocks.map(\.id))
            .map { (block: document.blocks[$0], indentation: indentation[$0]) }
    }

    private func nodeView(_ node: StudioDocumentNode, document: PersonalDocument) -> AnyView {
        if case .heading(let level) = node.block.kind {
            if level == 1 {
                return AnyView(
                    VStack(alignment: .leading, spacing: 20) {
                        blockView(node.block, document: document)
                        ForEach(node.children) { child in
                            nodeView(child, document: document)
                        }
                    }
                    .id(node.id)
                )
            }
            return AnyView(
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top) {
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { expanded.contains(node.id) },
                                set: { if $0 { expanded.insert(node.id) } else { expanded.remove(node.id) } }
                            )
                        ) {
                            if !node.children.isEmpty {
                                VStack(alignment: .leading, spacing: 16) {
                                    ForEach(node.children) { child in
                                        nodeView(child, document: document)
                                    }
                                }
                                .padding(.top, 14)
                            }
                            if editingBlockID == node.id { blockView(node.block, document: document) }
                        } label: {
                            HStack(spacing: 6) {
                                Text(node.block.title)
                                    .font(.system(size: DocumentReadingLayout.headingSize(level) * scale, weight: level <= 2 ? .bold : .semibold))
                                if changedHeadings.contains(node.id) {
                                    Circle().fill(Color.orange).frame(width: 7, height: 7)
                                        .help("Здесь есть непрочитанные правки")
                                }
                            }
                            .contextMenu {
                                Button("Читать отсюда") { speech.toggle(blockID: node.id, in: document) }
                                Button("Edit Heading…") { startEditing(node.block) }
                            }
                        }
                        changeMarker(for: node.id)
                    }
                    changeDetails(for: node.id)
                }
                .id(node.id)
            )
        }
        if node.block.markdown.hasPrefix("**Редакция:") {
            return AnyView(
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top) {
                        DisclosureGroup("О документе") {
                            blockView(node.block, document: document, showsChange: false).padding(.top, 10)
                        }.font(.callout).foregroundStyle(.secondary)
                        changeMarker(for: node.id)
                    }
                    changeDetails(for: node.id)
                }
                .id(node.id)
            )
        }
        return AnyView(blockView(node.block, document: document).id(node.id))
    }

    @ViewBuilder
    private func blockView(_ block: PersonalDocument.Block, document: PersonalDocument, showsChange: Bool = true) -> some View {
        if editingBlockID == block.id {
            VStack(alignment: .trailing, spacing: 8) {
                TextEditor(text: $editDraft)
                    .font(.system(size: 14 * scale, design: .monospaced))
                    .frame(minHeight: 90)
                    .padding(6)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    .focused($isEditorFocused)
                    .onAppear { isEditorFocused = true }
                HStack(spacing: 8) {
                    Button("Cancel") { editingBlockID = nil; model.isEditing = false }
                        .controlSize(.small)
                    Button("Save") {
                        let draft = editDraft
                        isSavingEdit = true
                        Task {
                            defer { isSavingEdit = false }
                            if await model.replace(block, with: draft) {
                                editingBlockID = nil
                                model.isEditing = false
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .disabled(isSavingEdit)
        } else {
            let blockThreads = visibleThreads(model.threadsByBlock[block.id] ?? [])
            let displayMD = block.shown
            let baseURL = model.fileURL?.deletingLastPathComponent()
            let style = BlockRenderer.Style(scale: scale)
            let rendered = PersonalDocumentRendering.attributed(
                displayMD, baseURL: baseURL,
                style: .init(scale: style.scale, text: style.text, secondary: style.secondary, link: style.link)
            )
            let attributed = rendered ?? NSAttributedString(string: displayMD, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12.5 * style.scale, weight: .regular),
                .foregroundColor: style.secondary,
            ])
            let sources = block.sources
            let sourceNames = sources.map { ($0.target as NSString).lastPathComponent }
            let citedEntries = sourceNames.isEmpty ? [] : citedNotes.entries(for: sourceNames)

            StudioQuotePlaces(text: attributed.string, quotes: blockThreads.map(\.selector)) { places in
                let placed = marks(for: blockThreads, at: places)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 10) {
                        Group {
                        if let url = DocumentMediaGallery.inlineImageURL(displayMD, baseURL: baseURL) {
                            if let note = citedNotes.inlineNote(for: url) {
                                DocumentMediaGallery(urls: [url], scale: scale, onOpen: { _ in openNote(note) })
                            } else {
                                DocumentMediaGallery(urls: [url], scale: scale)
                            }
                        } else if rendered == nil {
                            MarkdownTextView(content: displayMD, baseURL: baseURL, allowsTextSelection: false, scale: scale)
                                .contextMenu { Button("Редактировать") { startEditing(block) } }
                        } else {
                            StudioDocumentBlockText(
                                capture: capture,
                                documentURL: model.fileURL,
                                text: attributed,
                                marks: placed.marks,
                                onPointVoice: { quoted in
                                    Task { if let target = await model.target(for: block, quoted) { capture.point(at: target) } }
                                },
                                onReact: { quoted, emoji in
                                    Task { if let target = await model.target(for: block, quoted) { await model.add(target, text: nil, reaction: emoji) } }
                                },
                                onComment: { quoted, text in
                                    Task { if let target = await model.target(for: block, quoted) { await model.add(target, text: text, reaction: nil) } }
                                },
                                onReply: { thread, text in
                                    Task { await model.reply(to: thread, text: text) }
                                },
                                onSetStatus: { thread, status in
                                    Task { await model.setStatus(status, of: thread) }
                                },
                                onEditBlock: { startEditing(block) },
                                onOpenURL: { url in openLink(url, in: document) }
                            )
                        }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.accentColor.opacity((highlightedBlockID == block.id || speech.speakingBlockID == block.id) ? 0.16 : 0))
                                .padding(-6)
                        )

                        VStack(alignment: .center, spacing: 6) {
                            if showsChange { changeMarker(for: block.id) }
                            if !(inbox.questionsByBlock[block.id] ?? []).isEmpty {
                                Button {
                                    if !expandedQuestionBlocks.insert(block.id).inserted {
                                        expandedQuestionBlocks.remove(block.id)
                                    }
                                } label: {
                                    Text("❓")
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(expandedQuestionBlocks.contains(block.id) ? "Свернуть вопросы" : "Показать вопросы")
                                .help("Вопросы секретаря к абзацу")
                            }
                            if PersonalDocumentSpeech.spokenText(for: block) != nil {
                                Button { speech.toggle(blockID: block.id, in: document) } label: {
                                    Image(systemName: speech.speakingBlockID == block.id ? "stop.fill" : "speaker.wave.2")
                                }.buttonStyle(.borderless).foregroundStyle(.secondary).help("Читать отсюда / остановить")
                            }
                            if !sources.isEmpty {
                                Menu {
                                    ForEach(sources, id: \.id) { source in
                                        let name = (source.target as NSString).lastPathComponent
                                        let note = citedNotes.byMetadataName[name]
                                        let label = note.map { "\(source.id) · \($0.studioTitle)" } ?? source.id
                                        Button(label) {
                                            if let note {
                                                openNote(note)
                                            } else if let base = baseURL,
                                               let url = URL(string: source.target, relativeTo: base)?.absoluteURL {
                                                openLink(url, in: document)
                                            }
                                        }
                                    }
                                } label: {
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.tertiary)
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                                .help("Cited sources")
                            }
                        }
                    }

                    if showsChange { changeDetails(for: block.id) }

                    if expandedQuestionBlocks.contains(block.id) {
                        ForEach(inbox.questionsByBlock[block.id] ?? []) { question in
                            StudioQuestionCard(inbox: inbox, question: question, inline: true,
                                               onOpenSource: { openSource($0, in: document) },
                                               onAnswered: { url in
                                                   if inbox.questionsByBlock[block.id] == nil {
                                                       expandedQuestionBlocks.remove(block.id)
                                                   }
                                                   recentNotes.reload(changedFiles: [url])
                                               })
                        }
                    }

                    ForEach(placed.unplaced) { thread in
                        detachedThreadCard(thread)
                            .padding(.leading, 12)
                    }

                    if !citedEntries.isEmpty {
                        StudioCitedImages(entries: citedEntries, scale: scale, onOpenNote: { openNote($0) })
                    }
                    if case .body = block.kind {
                        afterParagraphNoteControl(block: block, plainText: attributed.string)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func changeMarker(for blockID: Int) -> some View {
        if inbox.changesByBlock[blockID] != nil {
            Button {
                if !expandedChangeBlocks.insert(blockID).inserted { expandedChangeBlocks.remove(blockID) }
            } label: {
                Text("📝")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expandedChangeBlocks.contains(blockID) ? "Свернуть правку" : "Показать правку")
            .help("Непрочитанная правка")
        }
    }

    @ViewBuilder
    private func changeDetails(for blockID: Int) -> some View {
        if expandedChangeBlocks.contains(blockID), let change = inbox.changesByBlock[blockID] {
            StudioChangeCard(change: change) {
                inbox.markSeen(change)
                expandedChangeBlocks.remove(blockID)
            }
        }
    }

    private func afterParagraphNoteControl(block: PersonalDocument.Block, plainText: String) -> some View {
        DocumentParagraphNoteControl(capture: capture, plainText: plainText, scale: scale,
            target: { await model.target(for: block, $0) },
            create: { await model.createNote(after: block, text: $0, plainBlockText: plainText) != nil })
    }

    private func detachedThreadCard(_ thread: DocumentCommentThread) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(thread.root.reaction ?? "💬")
            VStack(alignment: .leading, spacing: 3) {
                if let quote = thread.root.quote, !quote.isEmpty {
                    Text("“\(quote)”").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if let text = thread.root.text, !text.isEmpty {
                    Text(text).font(.system(size: 12))
                }
                if let via = thread.root.via, let url = StudioNoteLink.referenceURL(via), let document = model.document {
                    Button("Открыть заметку") { openLink(url, in: document) }.controlSize(.small)
                }
            }
            Spacer()
            Button("Resolve") {
                Task { await model.setStatus(.resolved, of: thread) }
            }
            .controlSize(.mini)
        }
        .padding(8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private func startEditing(_ block: PersonalDocument.Block) {
        guard !isSavingEdit else { return }
        guard !model.secretary.isRunning else { model.errorMessage = "Секретарь редактирует документ."; return }
        editDraft = block.markdown
        editingBlockID = block.id
        model.isEditing = true
    }

    private func visibleThreads(_ list: [DocumentCommentThread]) -> [DocumentCommentThread] {
        showsResolved ? list : list.filter { !$0.status.isClosed }
    }

    private func marks(for threads: [DocumentCommentThread], at places: [TextQuoteSelector: StudioQuotePlace])
        -> (marks: [StudioBlockTextView.Mark], unplaced: [DocumentCommentThread]) {
        var marks: [StudioBlockTextView.Mark] = []
        var unplaced: [DocumentCommentThread] = []
        for thread in threads {
            switch places[thread.selector] {
            case .stands(let range): marks.append(.init(thread: thread, range: range, isFocused: focusedThreadID == thread.id))
            case .gone: unplaced.append(thread)
            case nil: break
            }
        }
        return (marks, unplaced)
    }

    private func reveal(blockID: Int, in document: PersonalDocument, proxy: ScrollViewProxy) {
        // Only the headings that enclose the target: opening every heading above
        // it turned the outline into the whole 400 KB document at once.
        expanded.formUnion(document.headings(around: blockID).map(\.id))
        highlightedBlockID = blockID
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(blockID, anchor: .center)
            try? await Task.sleep(for: .milliseconds(150))
            proxy.scrollTo(blockID, anchor: .center)
            try? await Task.sleep(for: .seconds(2))
            if highlightedBlockID == blockID {
                withAnimation(.easeOut(duration: 0.4)) { highlightedBlockID = nil }
            }
        }
    }

    private func focusThread(_ id: String) {
        focusedThreadID = id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            if focusedThreadID == id { focusedThreadID = nil }
        }
    }

    private func openLink(_ url: URL, in document: PersonalDocument) {
        if url.isFileURL, url.path == model.fileURL?.path, let fragment = url.fragment,
           let target = document.blocks.first(where: { $0.anchor == fragment }) {
            revealBlockID = target.id
            return
        }
        if let note = StudioNoteLink.resolve(url, in: recentNotes.notesByURLPath) {
            openNote(note)
        } else if url.isFileURL {
            Task { @MainActor in
                await recentNotes.waitUntilLoaded()
                if let note = StudioNoteLink.resolve(url, in: recentNotes.notesByURLPath) {
                    openNote(note)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        } else {
            StudioExternalLink.open(url)
        }
    }

    private func openNote(_ note: StudioLibraryNote) {
        panels.open(note)
    }
}

/// Observes `recentNotes.revision` outside `StudioDocumentView.body` and updates
/// `citedNotes` only when a note referenced by the document actually changed.
private struct StudioDocumentNotesObserver: View {
    let recentNotes: RecentNotes
    let document: PersonalDocument?
    let baseURL: URL?
    @Binding var citedNotes: StudioDocumentCitedNotes

    @State private var references = StudioDocumentCitedNotes.References.empty

    private struct DocumentKey: Equatable {
        let text: String?
        let baseURL: URL?
    }

    private struct ResolveKey: Equatable {
        let references: StudioDocumentCitedNotes.References
        let revision: UInt64
    }

    var body: some View {
        Color.clear
            .task(id: DocumentKey(text: document?.text, baseURL: baseURL)) {
                let doc = document, base = baseURL
                let extracted = await Task.detached(priority: .userInitiated) {
                    StudioDocumentCitedNotes.References.extract(from: doc, baseURL: base)
                }.value
                guard !Task.isCancelled else { return }
                if references != extracted { references = extracted }
            }
            .task(id: ResolveKey(references: references, revision: recentNotes.revision)) {
                let next = StudioDocumentCitedNotes.resolve(
                    references: references,
                    notesByMetadataName: recentNotes.notesByMetadataName,
                    notesByURLPath: recentNotes.notesByURLPath
                )
                if citedNotes != next { citedNotes = next }
            }
    }
}

/// Isolates `capture.isRecording` / `capture.listeningAnchor` observation per block
/// so starting or stopping capture never invalidates `StudioDocumentView.body`.
private struct StudioDocumentBlockText: View {
    let capture: CaptureSession
    let documentURL: URL?
    let text: NSAttributedString
    let marks: [StudioInlineMarks.Mark]
    let onPointVoice: (QuotedText) -> Void
    let onReact: (QuotedText, String) -> Void
    let onComment: (QuotedText, String) -> Void
    let onReply: (DocumentCommentThread, String) -> Void
    let onSetStatus: (DocumentCommentThread, DocumentCommentStatus) -> Void
    let onEditBlock: () -> Void
    let onOpenURL: (URL) -> Void

    var body: some View {
        let listening = capture.listeningAnchor.flatMap { $0.target.documentURL == documentURL ? $0.target.selector : nil }
        StudioQuotePlaces(text: text.string, quotes: listening.map { [$0] } ?? []) { places in
            StudioBlockTextView(
                text: text,
                marks: marks,
                activeVoiceRange: listening.flatMap { places[$0]?.range },
                actions: .init(
                    isRecording: capture.isRecording,
                    onPointVoice: onPointVoice,
                    onReact: onReact,
                    onComment: onComment,
                    onReply: onReply,
                    onSetStatus: onSetStatus,
                    onEditBlock: onEditBlock,
                    onOpenURL: onOpenURL
                )
            )
        }
    }
}

enum StudioQuotePlace: Equatable {
    case stands(NSRange), gone
    var range: NSRange? { if case .stands(let range) = self { range } else { nil } }
}

/// Finds quotes in a drawn text without holding up its drawing: a quote that is not looked for yet has no place.
private struct StudioQuotePlaces<Content: View>: View {
    let text: String
    let quotes: [TextQuoteSelector]
    @ViewBuilder let content: ([TextQuoteSelector: StudioQuotePlace]) -> Content

    private struct Asked: Equatable { var text = "", quotes: [TextQuoteSelector] = [] }
    @State private var found: (text: String, places: [TextQuoteSelector: StudioQuotePlace]) = ("", [:])

    var body: some View {
        content(found.text == text ? found.places : [:])
            .task(id: Asked(text: text, quotes: quotes)) {
                guard !quotes.isEmpty else { return }
                // After a failure, which the core has logged, the comments still stand under their paragraph.
                let ranges = (try? await TextQuoteSelector.ranges(of: quotes, in: text)) ?? quotes.map { _ in nil }
                guard !Task.isCancelled else { return }
                let places = zip(quotes, ranges).map { ($0, $1.map(StudioQuotePlace.stands) ?? .gone) }
                found = (text, Dictionary(places, uniquingKeysWith: { first, _ in first }))
            }
    }
}
