#if os(iOS)
    import PDFKit
    import SwiftUI
    import WimmDocumentUI
    import WimmDomain
    import WimmInfrastructure

    /// Screen 1, "Заметки": the library, newest day first, a kind filter and a
    /// search that also finds blocks of the personal document.
    struct NotesTab: View {
        @EnvironmentObject var appState: AppState
        @AppStorage("PersonalDocument.iOS.source") private var documentSource = "synced"
        @State private var showRecoveryAlert = false
        @State private var searchText = ""
        @State private var filter: RecordingFilter = .all
        @State private var showStatus = false
        @State private var showQueue = false
        @State private var editMode: EditMode = .inactive
        @State private var selection: Set<String> = []
        @State private var documentHits: [DocumentSearch.Hit] = []

        var body: some View {
            NavigationStack {
                RecordingsList(searchText: searchText, filter: filter, documentHits: documentHits,
                               selection: $selection)
                    .environment(\.editMode, $editMode)
                    .navigationTitle(L10n.iOS.Tabs.notes)
                    .navigationBarTitleDisplayMode(.large)
                    .searchable(
                        text: $searchText,
                        placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: Text(L10n.iOS.List.searchPromptWithDocument)
                    )
                    .safeAreaInset(edge: .top, spacing: 0) {
                        NoteFilterBar(filter: $filter, showsChats: appState.recordingList.hasChats || filter == .chat)
                    }
                    .overlay {
                        if appState.recordingList.isLoading && !appState.recordingList.isWaiting && appState.recordings.isEmpty {
                            ProgressView(L10n.iOS.Root.loading)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.regularMaterial)
                        }
                    }
                    .alert(L10n.iOS.Success.recoveryComplete, isPresented: $showRecoveryAlert) {
                        Button(L10n.Common.ok, role: .cancel) {}
                    } message: {
                        Text(appState.recoveryMessage ?? "")
                    }
                    .refreshable {
                        await appState.syncNow(fullScan: true)
                        await appState.recordingList.reload(all: true)
                    }
                    .toolbar {
                        if editMode.isEditing {
                            ToolbarItem(placement: .navigationBarLeading) {
                                BulkRetranscribeMenu(
                                    urls: selectedAudioURLs,
                                    queue: appState.processingQueue
                                ) {
                                    editMode = .inactive
                                    selection = []
                                    showQueue = true
                                }
                            }
                        } else {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button {
                                    showStatus = true
                                } label: {
                                    Image(systemName: "slider.horizontal.3")
                                }
                                .accessibilityLabel(L10n.iOS.Status.title)
                            }
                            ToolbarItem(placement: .navigationBarTrailing) {
                                NavigationLink {
                                    TrashListView()
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .accessibilityLabel(L10n.iOS.Trash.title)
                            }
                        }
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button(editMode.isEditing ? L10n.Common.cancel : L10n.iOS.Reprocess.select) {
                                withAnimation {
                                    editMode = editMode.isEditing ? .inactive : .active
                                    selection = []
                                }
                            }
                        }
                    }
                    .sheet(isPresented: $showStatus) {
                        StatusSheet()
                            .environmentObject(appState)
                    }
                    .sheet(isPresented: $showQueue) {
                        ProcessingQueueView(queue: appState.processingQueue)
                            .environmentObject(appState)
                    }
                    .onReceive(appState.$recoveryMessage) { message in
                        if message != nil {
                            showRecoveryAlert = true
                        }
                    }
                    .task(id: DocumentQuery(text: searchText, filter: filter, source: documentSource)) {
                        await searchDocument()
                    }
            }
        }

        private struct DocumentQuery: Equatable {
            let text: String
            let filter: RecordingFilter
            let source: String
        }

        /// Only the Mac's copy: its block ids are the ones the Document tab shows.
        private func searchDocument() async {
            let query = searchText
            guard filter == .all, documentSource == "synced",
                  !DocumentSearch.normalize(query).isEmpty else {
                documentHits = []
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
            let hits = await Task.detached(priority: .userInitiated) { () -> [DocumentSearch.Hit] in
                guard let snapshot = IOSDocumentCopy.load(), let document = try? await PersonalDocument(text: snapshot.text) else { return [] }
                return DocumentSearch.hits(in: document, query: query, limit: 5)
            }.value
            if !Task.isCancelled { documentHits = hits }
        }
    }

    extension NotesTab {
        fileprivate var selectedAudioURLs: [URL] {
            guard !selection.isEmpty else { return [] }
            return appState.recordingList.notes(selection).filter { $0.mediaKind == .audio }.map(\.fileURL)
        }
    }

    // MARK: - Filter

    struct NoteFilterBar: View {
        @Binding var filter: RecordingFilter
        let showsChats: Bool

        var body: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(RecordingFilter.allCases.filter { $0 != .chat || showsChats }, id: \.self) { item in
                        Button {
                            filter = item
                        } label: {
                            Text(item.title)
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                .foregroundStyle(filter == item ? WimmTheme.paper : WimmTheme.graphite)
                                .background(filter == item ? WimmTheme.graphite : WimmTheme.card, in: Capsule())
                                .overlay(Capsule().strokeBorder(filter == item ? .clear : WimmTheme.hairline,
                                                                lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(filter == item ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
            .background(WimmTheme.paper)
        }
    }

    extension RecordingFilter {
        var title: String {
            switch self {
            case .all: L10n.iOS.List.Filter.all
            case .voice: L10n.iOS.List.Filter.voice
            case .photo: L10n.iOS.List.Filter.photo
            case .scan: L10n.iOS.List.Filter.scan
            case .text: L10n.iOS.List.Filter.text
            case .chat: L10n.iOS.List.Filter.chat
            case .untranscribed: L10n.iOS.List.Filter.untranscribed
            }
        }
    }

    // MARK: - List

    struct RecordingsList: View {
        @EnvironmentObject var appState: AppState
        @Environment(\.editMode) private var editMode
        let searchText: String
        let filter: RecordingFilter
        let documentHits: [DocumentSearch.Hit]
        @Binding var selection: Set<String>

        @State private var groups: [RecordingDayGroup] = []
        @State private var isFiltered = false
        @State private var searchProblem: String?
        @State private var shownRun: PhotoRunSelection?

        private var list: RecordingListModel { appState.recordingList }
        private var isEditing: Bool { editMode?.wrappedValue.isEditing == true }

        private var refreshKey: RecordingsRefreshKey {
            RecordingsRefreshKey(
                query: DocumentSearch.normalize(searchText),
                revision: list.revision,
                filter: filter,
                groupsPhotos: !isEditing
            )
        }

        /// The core searches the notes; a newer keystroke cancels the older pass.
        private func refresh(_ key: RecordingsRefreshKey) async {
            if !key.query.isEmpty {
                try? await Task.sleep(for: .milliseconds(150))
                if Task.isCancelled { return }
            }
            var found: Set<String>?, problem: String?
            if !key.query.isEmpty {
                do { found = try await list.find(key.query) } catch { (found, problem) = ([], error.localizedDescription) }
            }
            guard let result = await RecordingDayGroup.groups(appState.recordings, filter: key.filter, found: found,
                                                              groupsPhotos: key.groupsPhotos),
                  !Task.isCancelled else { return }
            groups = result
            searchProblem = problem
            isFiltered = !key.query.isEmpty || key.filter != .all
        }

        private var scope: RecordingListModel.Scope {
            refreshKey.query.isEmpty ? .browse(filter) : .search
        }

        private func dayLabel(_ date: Date) -> String {
            let calendar = Calendar.current
            if calendar.isDateInToday(date) {
                return L10n.iOS.Day.today
            } else if calendar.isDateInYesterday(date) {
                return L10n.iOS.Day.yesterday
            } else {
                return date.formatted(.dateTime.weekday(.wide).day().month(.wide))
            }
        }

        var body: some View {
            List(selection: $selection) {
                if !documentHits.isEmpty {
                    Section {
                        ForEach(documentHits) { hit in
                            Button {
                                appState.documentFocus = hit.blockID
                                appState.rootTab = .document
                            } label: {
                                DocumentHitRow(hit: hit)
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(WimmTheme.card)
                            .selectionDisabled()
                        }
                    } header: {
                        sectionHeader(L10n.iOS.List.inDocument(documentHits.count))
                    }
                }
                ForEach(groups) { group in
                    Section {
                        ForEach(group.rows) { row in
                            rowView(row)
                                .listRowBackground(WimmTheme.card)
                                .listRowSeparatorTint(WimmTheme.hairline)
                        }
                    } header: {
                        sectionHeader(dayLabel(group.id))
                    }
                }
                if list.hasMore && !list.isLoading && list.scope == scope && !groups.isEmpty {
                    if let failure = list.failure {
                        // Tried again by hand: a row that asks as it appears would come back after each failure.
                        Button { Task { await list.showMore() } } label: { Label(failure, systemImage: "exclamationmark.triangle") }
                            .font(.system(size: 13))
                            .listRowBackground(Color.clear)
                            .selectionDisabled()
                    } else {
                        // The end of the built rows: the next page loads as it scrolls into view.
                        HStack { Spacer(); ProgressView(); Spacer() }
                            .listRowBackground(Color.clear)
                            .selectionDisabled()
                            .onAppear { Task { await list.showMore() } }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(WimmTheme.paper)
            // A partial publication reruns grouping, never the page load.
            .task(id: scope) {
                if scope == .search {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard !Task.isCancelled else { return }
                await list.setScope(scope)
            }
            .task(id: refreshKey) { await refresh(refreshKey) }
            .sheet(item: $shownRun) { run in
                PhotoRunSheet(recordings: run.recordings)
                    .environmentObject(appState)
            }
            .overlay {
                if !groups.isEmpty || !documentHits.isEmpty {
                    EmptyView()
                } else if let problem = searchProblem ?? list.failure {
                    // Notes that could not be read are not an empty library.
                    ContentUnavailableView(problem, systemImage: "exclamationmark.triangle")
                } else if list.isWaiting {
                    ContentUnavailableView(L10n.iOS.Secretary.recordingFirst, systemImage: "mic.circle")
                } else if list.isLoading {
                    ProgressView()
                } else if isFiltered && !appState.recordings.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else if appState.recordings.isEmpty {
                    ContentUnavailableView(
                        L10n.iOS.List.emptyTitle,
                        systemImage: "mic.circle",
                        description: Text(L10n.iOS.List.emptyDescription)
                    )
                }
            }
        }

        private func sectionHeader(_ text: String) -> some View {
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WimmTheme.secondaryText)
                .textCase(.uppercase)
        }

        @ViewBuilder
        private func rowView(_ row: RecordingListRow) -> some View {
            switch row {
            case .note(let recording):
                NavigationLink {
                    RecordingDetailView(recording: recording)
                } label: {
                    NoteRow(recording: recording,
                            cloud: appState.cloudStates?.state(of: recording.fileURL))
                }
                .tag(recording.id)
                .contextMenu {
                    ShareLink(item: recording.fileURL)
                    Button(role: .destructive) {
                        delete(recording)
                    } label: {
                        Label(L10n.Common.delete, systemImage: "trash")
                    }
                }
                .swipeActions {
                    // No destructive role: with it iOS removes the row itself while `groups`
                    // still has it. The likely cause of the 1.29 crash on a delete
                    // (2026-12-24, "Invalid_Number_Of_Items_In_Section").
                    Button {
                        delete(recording)
                    } label: {
                        Label(L10n.Common.delete, systemImage: "trash")
                    }
                    .tint(.red)
                }
            case .photos(let run):
                Button {
                    shownRun = PhotoRunSelection(recordings: run)
                } label: {
                    PhotoRunRow(recordings: run, cloud: appState.cloudStates.map { states in
                        NoteCloudState.worst(run.map { states.state(of: $0.fileURL) })
                    })
                }
                .buttonStyle(.plain)
                .selectionDisabled()
            }
        }

        /// The row goes with the tap; moving the files and reading the folder again take longer.
        private func delete(_ recording: Recording) {
            groups = groups.compactMap { $0.without(recording.id) }
            let state = appState
            Task { await state.deleteRecording(recording) }
        }
    }

    struct PhotoRunSelection: Identifiable {
        let recordings: [Recording]
        var id: String { recordings.first?.id ?? "" }
    }

    // MARK: - Rows

    /// Decision 13: preview square on the left; time and text on the right.
    struct NoteRow: View {
        let recording: Recording
        /// Nil shows no cloud glyph (no sync on this device).
        var cloud: NoteCloudState?

        var body: some View {
            HStack(alignment: .center, spacing: 12) {
                NotePreviewSquare(recording: recording)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(recording.timestamp.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(WimmTheme.secondaryText)
                        if let cloud { NoteCloudGlyph(state: cloud) }
                        if recording.facets.needsRun {
                            Spacer(minLength: 0)
                            Text(L10n.iOS.List.untranscribed)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                                .foregroundStyle(WimmTheme.rgb(0x8A4B00))
                                .background(WimmTheme.rgb(0xFFF1D6), in: Capsule())
                        }
                    }
                    if let text = NoteRow.previewText(recording) {
                        Text(text)
                            .font(.system(size: 14))
                            .lineSpacing(2)
                            .lineLimit(3)
                            .foregroundStyle(WimmTheme.graphite)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
        }

        /// The start of the text; nothing for a photo without text (no word "Фото").
        static func previewText(_ recording: Recording) -> String? {
            let text = recording.titlePreview.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            if recording.facets.kind == .photo,
               [L10n.iOS.Capture.photo, L10n.iOS.Recording.titlePhoto, "Photo", "Фото"].contains(text) {
                return nil
            }
            return text
        }
    }

    /// Photos in a row: the first in the square with the count, the rest small under the time.
    struct PhotoRunRow: View {
        let recordings: [Recording]
        /// The run's least settled photo; nil shows no cloud glyph.
        var cloud: NoteCloudState?

        private var timeRange: String {
            let times = recordings.map(\.timestamp).sorted()
            let first = times.first?.formatted(date: .omitted, time: .shortened) ?? ""
            let last = times.last?.formatted(date: .omitted, time: .shortened) ?? ""
            return first == last ? first : "\(first)–\(last)"
        }

        var body: some View {
            let tiles = PhotoRuns.smallTiles(count: recordings.count)
            HStack(alignment: .center, spacing: 12) {
                ZStack(alignment: .bottom) {
                    NoteThumbnailView(url: recordings[0].fileURL, side: 56)
                    Text("\(recordings.count)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.6))
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(timeRange)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(WimmTheme.secondaryText)
                        if let cloud { NoteCloudGlyph(state: cloud) }
                    }
                    HStack(spacing: 6) {
                        ForEach(recordings.dropFirst().prefix(tiles.shown), id: \.id) { recording in
                            NoteThumbnailView(url: recording.fileURL, side: 36)
                        }
                        if tiles.more > 0 {
                            Text("+\(tiles.more)")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(WimmTheme.secondaryText)
                                .padding(.horizontal, 10)
                                .frame(height: 36)
                                .background(WimmTheme.paper, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.iOS.List.photosInRow(recordings.count, timeRange))
        }
    }

    /// Beside the time: whether the note reached iCloud. Quiet when it did.
    struct NoteCloudGlyph: View {
        let state: NoteCloudState

        var body: some View {
            Image(systemName: state.systemImage)
                .font(.system(size: 11))
                .foregroundStyle(color)
                .accessibilityLabel(label)
        }

        private var color: Color {
            switch state {
            case .inCloud: WimmTheme.secondaryText.opacity(0.5)
            case .waiting, .notQueued: WimmTheme.secondaryText
            case .failed: WimmTheme.rgb(0x8A4B00)
            }
        }

        private var label: String {
            switch state {
            case .inCloud: L10n.iOS.List.cloudInCloud
            case .waiting: L10n.iOS.List.cloudWaiting
            case .failed: L10n.iOS.List.cloudFailed
            case .notQueued: L10n.iOS.List.cloudNotQueued
            }
        }
    }

    /// The square: a photo or a scan's page; for voice, text and chats a grey
    /// glyph. Duration and page count stand on the square itself.
    struct NotePreviewSquare: View {
        let recording: Recording
        @State private var pageImage: UIImage?
        @State private var pageCount: Int?

        private var glyph: String {
            switch recording.facets.kind {
            case .voice: "mic"
            case .photo: "photo"
            case .scan: "doc.viewfinder"
            case .text: "text.alignleft"
            case .chat: "bubble.left"
            }
        }

        private var kindLabel: String {
            switch recording.facets.kind {
            case .voice: L10n.iOS.List.Filter.voice
            case .photo: L10n.iOS.List.Filter.photo
            case .scan: L10n.iOS.List.Filter.scan
            case .text: L10n.iOS.List.Filter.text
            case .chat: L10n.iOS.List.Filter.chat
            }
        }

        private var caption: String? {
            switch recording.facets.kind {
            case .voice:
                guard recording.durationSeconds > 0 else { return nil }
                return Duration.seconds(recording.durationSeconds.rounded())
                    .formatted(.time(pattern: recording.durationSeconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
            case .scan:
                return pageCount.map { L10n.iOS.List.pages($0) }
            case .photo, .text, .chat:
                return nil
            }
        }

        var body: some View {
            ZStack(alignment: .bottom) {
                switch recording.facets.kind {
                case .photo:
                    NoteThumbnailView(url: recording.fileURL, side: 56)
                case .scan where pageImage != nil:
                    Image(uiImage: pageImage!)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                default:
                    VStack(spacing: 3) {
                        Image(systemName: glyph)
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(WimmTheme.rgb(0x9AA0A6))
                        if let caption, recording.facets.kind != .scan {
                            Text(caption)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(WimmTheme.secondaryText)
                        }
                    }
                    .frame(width: 56, height: 56)
                    .background(WimmTheme.paper)
                }
                if recording.facets.kind == .scan, let caption {
                    Text(caption)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.6))
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(WimmTheme.selectedTab, lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(caption.map { "\(kindLabel), \($0)" } ?? kindLabel)
            .task(id: recording.id) {
                guard recording.facets.kind == .scan, pageImage == nil else { return }
                let url = recording.fileURL
                let side = 56 * UIScreen.main.scale
                let key = NoteThumbnailCache.key(for: url, maxPixel: side)
                if let key, let cached = NoteThumbnailCache.scanPage(forKey: key) {
                    pageImage = cached.image
                    pageCount = cached.pageCount
                    return
                }
                let (image, count) = await Task.detached(priority: .utility) { () -> (UIImage?, Int?) in
                    guard let document = PDFDocument(url: url) else { return (nil, nil) }
                    let image = document.page(at: 0)?.thumbnail(of: CGSize(width: side, height: side), for: .mediaBox)
                    return (image, document.pageCount)
                }.value
                if let key, image != nil || count != nil {
                    NoteThumbnailCache.storeScanPage(image, pageCount: count, forKey: key)
                }
                pageImage = image
                pageCount = count
            }
        }
    }

    struct DocumentHitRow: View {
        let hit: DocumentSearch.Hit

        var body: some View {
            VStack(alignment: .leading, spacing: 3) {
                if !hit.path.isEmpty {
                    Text(hit.path.joined(separator: " › "))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WimmTheme.cobalt)
                        .lineLimit(1)
                }
                (Text(hit.before)
                    + Text(hit.match).bold().foregroundColor(WimmTheme.graphite)
                    + Text(hit.after))
                    .font(.system(size: 14))
                    .foregroundStyle(WimmTheme.graphite.opacity(0.85))
                    .lineLimit(3)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    /// All photos of one row; each opens its own note.
    struct PhotoRunSheet: View {
        @EnvironmentObject var appState: AppState
        let recordings: [Recording]
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6)], spacing: 6) {
                        ForEach(recordings) { recording in
                            NavigationLink {
                                RecordingDetailView(recording: recording)
                            } label: {
                                NoteThumbnailView(url: recording.fileURL, side: 104)
                            }
                        }
                    }
                    .padding(16)
                }
                .background(WimmTheme.paper)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.Common.done) { dismiss() }
                    }
                }
            }
        }
    }

    /// "Transcribe again" for the notes picked in selection mode. The jobs go
    /// into the shared processing queue, which runs one at a time.
    private struct BulkRetranscribeMenu: View {
        let urls: [URL]
        @ObservedObject var queue: ProcessingQueue
        let onQueued: () -> Void

        var body: some View {
            Menu {
                // The two explicit choices cover the configured model too.
                // Never offer a generic action that could conceal a cloud run.
                Button(L10n.iOS.Reprocess.retranscribeOnDevice) { enqueue(.transcribeLocal) }
                if !PrivateMode.isEnabled, let cloud = TranscriptKind.cloud.retranscriptionModel() {
                    Button(L10n.iOS.Reprocess.retranscribeCloud(cloud)) { enqueue(.transcribeCloud) }
                }
            } label: {
                Label(L10n.iOS.Reprocess.selected(urls.count), systemImage: "waveform.badge.magnifyingglass")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(urls.isEmpty)
        }

        private func enqueue(_ kind: ProcessingJobKind) {
            queue.enqueue(urls, kind: kind)
            queue.start()
            onQueued()
        }
    }

    #Preview {
        ContentView()
            .environmentObject(AppState())
    }
#endif
