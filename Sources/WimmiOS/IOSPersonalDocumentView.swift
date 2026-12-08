#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import WimmDocumentUI
import WimmInfrastructure

/// A small reader over the personal document. By default it shows the copy the
/// Mac publishes through CloudKit (`PersonalDocumentSync`), as the feed model
/// (`appState.documentFeed`) has parsed it; a user-selected file, including one
/// in iCloud Drive, is the alternative. It never writes to either.
///
/// Screen 8: the text alone, section after section, in a large size — no
/// cards, question markers or change marks. A tap on a paragraph opens the
/// reply sheet (screen 10).
struct IOSPersonalDocumentView: View {
    @EnvironmentObject private var appState: AppState
    /// The block a search match opened, shown marked for a moment.
    @State private var focused: Int?
    @AppStorage("PersonalDocument.iOS.bookmark") private var bookmark: Data?
    /// "synced" (the Mac's copy) or "file" (the bookmark).
    @AppStorage("PersonalDocument.iOS.source") private var source = "synced"
    @Environment(\.scenePhase) private var scenePhase
    @State private var document: PersonalDocument?
    @State private var syncedAt: Date?
    @State private var choosingFile = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var replyTarget: ReplyTarget?
    @State private var docName = "me_structured.md"
    @AppStorage(TTSVoiceChoice.iOSDocumentVoiceKey) private var ttsVoice = TTSVoiceChoice.autoID
    @State private var speech = PersonalDocumentSpeech(synthesizer: NeuralPersonalDocumentSpeechSynthesizer())

    var body: some View {
        Group {
            if let document {
                ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if source == "synced", let syncedAt {
                            Text(L10n.PersonalDocument.syncedFromMac(syncedAt.formatted(.relative(presentation: .named))))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(document.blocks) { block in
                            Group {
                            switch block.kind {
                            case .hidden:
                                EmptyView()
                            case .heading(let level):
                                Text(block.markdown.drop(while: { $0 == "#" || $0.isWhitespace }))
                                    .font(.system(size: level == 1 ? 28 : (level == 2 ? 23 : 20), weight: .bold))
                                    .foregroundStyle(WimmTheme.graphite)
                                    .padding(.top, level <= 2 ? 14 : 6)
                            case .body:
                                Text(DocumentText.reading(block.markdown))
                                    .font(.system(size: 18))
                                    .lineSpacing(6)
                                    .foregroundStyle(WimmTheme.graphite)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                    .onTapGesture { replyTarget = ReplyTarget(block: block, document: document) }
                            }
                            }
                            .id(block.id)
                            .background((focused == block.id || speech.speakingBlockID == block.id) ? WimmTheme.cobalt.opacity(0.10) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contextMenu {
                                // Built with the row: whether the block has spoken text is
                                // checked on the tap, not on every body pass.
                                if !StudioInbox.isHidden(block) {
                                    Button(L10n.PersonalDocument.Speech.readFromHere, systemImage: "speaker.wave.2") {
                                        guard PersonalDocumentSpeech.spokenText(for: block, in: document) != nil else { return }
                                        speech.start(from: block.id, in: document)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(20)
                    .frame(maxWidth: .infinity)
                }
                .refreshable { await load(refreshSynced: true) }
                .onAppear { scrollToFocus(proxy) }
                .onChange(of: appState.documentFocus) { _, _ in scrollToFocus(proxy) }
                .onChange(of: speech.speakingBlockID) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                }
                }
            } else if !isLoading {
                ContentUnavailableView {
                    Label(L10n.PersonalDocument.title, systemImage: "doc.richtext")
                } description: {
                    Text(source == "synced" ? L10n.PersonalDocument.notSyncedYet : L10n.PersonalDocument.chooseDescription)
                } actions: {
                    Button(L10n.PersonalDocument.choose) { choosingFile = true }
                }
            }
        }
        .background(WimmTheme.paper)
        .navigationTitle(L10n.PersonalDocument.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $replyTarget) { target in
            ParagraphReplySheet(target: target, docName: docName,
                                path: (source == "synced" && target.document.text == appState.documentFeed.document?.text
                                       ? appState.documentFeed.paths[target.block.id]
                                       : DocumentFeed.headingPaths(in: target.document)[target.block.id]) ?? [])
                .environmentObject(appState)
        }
        .overlay { if isLoading { ProgressView() } }
        .onAppear {
            speech.setVoiceIdentifier(ttsVoice.isEmpty ? nil : ttsVoice, restartIfSpeaking: false)
        }
        .onChange(of: ttsVoice) { _, id in
            speech.setVoiceIdentifier(id.isEmpty ? nil : id)
        }
        .onDisappear { speech.stop() }
        .onChange(of: document?.text) { _, _ in
            if let document { speech.align(to: document) } else { speech.stop() }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let document {
                    Button {
                        if speech.isSpeaking { speech.stop() } else { speech.startFromBeginning(in: document) }
                    } label: {
                        Image(systemName: speech.isSpeaking ? "stop.fill" : "speaker.wave.2")
                    }
                    .accessibilityLabel(speech.isSpeaking ? L10n.PersonalDocument.Speech.stop : L10n.PersonalDocument.Speech.readDocument)
                }
                Menu(L10n.PersonalDocument.title, systemImage: "ellipsis.circle") {
                    Button(L10n.PersonalDocument.fromMac, systemImage: source == "synced" ? "checkmark" : "laptopcomputer") {
                        guard source != "synced" else { return }
                        source = "synced"
                        document = nil
                        Task { await load(refreshSynced: true) }
                    }
                    Button(L10n.PersonalDocument.choose, systemImage: source == "file" ? "checkmark" : "folder") { choosingFile = true }
                }
                .disabled(isLoading)
            }
        }
        .fileImporter(isPresented: $choosingFile,
                      allowedContentTypes: [UTType(filenameExtension: "md") ?? .plainText,
                                            UTType(filenameExtension: "markdown") ?? .plainText]) { result in
            switch result {
            case .success(let url): Task { await load(selectedURL: url) }
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
        // The cloud copy is fetched by every sync and by pull-to-refresh; here the
        // feed's parsed copy is shown, and followed as it changes.
        .task { await load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await load() } }
        }
        .onReceive(appState.documentFeed.$document) { showSynced($0) }
        .alert(L10n.PersonalDocument.title, isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button(L10n.Common.ok, role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    /// A search match on the notes list: scroll to its block and mark it briefly.
    private func scrollToFocus(_ proxy: ScrollViewProxy) {
        guard let block = appState.documentFocus, source == "synced" else { return }
        appState.documentFocus = nil
        withAnimation { proxy.scrollTo(block, anchor: .top) }
        focused = block
        Task {
            try? await Task.sleep(for: .seconds(2))
            if focused == block { withAnimation { focused = nil } }
        }
    }

    /// The Mac's copy: the feed model's parsed one (one parse for both tabs);
    /// `refreshSynced` also asks the cloud for a newer one. Offline, the cached
    /// copy simply stays.
    @MainActor
    private func load(refreshSynced: Bool = false, selectedURL: URL? = nil) async {
        guard selectedURL == nil, source == "synced" else { return await loadFile(selectedURL: selectedURL) }
        let feed = appState.documentFeed
        showSynced(feed.document)
        guard !isLoading else { return }
        isLoading = document == nil
        defer { isLoading = false }
        await feed.reload(refresh: refreshSynced)
        showSynced(feed.document)
    }

    /// `documentInfo` is set before `document` (`DocumentFeedModel.show`), so a
    /// new document arrives with its own info.
    @MainActor
    private func showSynced(_ current: PersonalDocument?) {
        guard source == "synced", let current else { return }
        if document?.text != current.text { document = current }
        if let info = appState.documentFeed.documentInfo {
            if syncedAt != info.publishedAt { syncedAt = info.publishedAt }
            if docName != info.fileName { docName = info.fileName }
        }
    }

    @MainActor
    private func loadFile(selectedURL: URL?) async {
        guard !isLoading, selectedURL != nil || bookmark != nil else { return }
        isLoading = true
        defer { isLoading = false }
        let savedBookmark = bookmark
        do {
            let (loaded, updatedBookmark) = try await Task.detached(priority: .userInitiated) {
                var stale = false
                let url: URL
                if let selectedURL { url = selectedURL }
                else if let savedBookmark {
                    url = try URL(resolvingBookmarkData: savedBookmark, options: [],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                } else { throw CocoaError(.fileNoSuchFile) }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                var coordinationError: NSError?
                var contents: Result<String, Error> = .failure(CocoaError(.fileReadUnknown))
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { target in
                    contents = Result { try String(contentsOf: target, encoding: .utf8) }
                }
                if let coordinationError { throw coordinationError }
                let text = try contents.get()
                let data = try url.bookmarkData(options: .minimalBookmark,
                                                includingResourceValuesForKeys: nil, relativeTo: nil)
                return (PersonalDocument(text: text), data)
            }.value
            document = loaded
            bookmark = updatedBookmark
            source = "file"
            syncedAt = nil
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }
}
#endif
