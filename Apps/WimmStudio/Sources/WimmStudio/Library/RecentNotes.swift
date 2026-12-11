import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

/// A bounded full-text HUD slice (`HUDNoteWindow`) and a compact, incremental
/// timeline projection. A `hudOnly` store (light Studio) builds the HUD slice
/// alone: `allNotes` and both indexes stay empty there.
@MainActor @Observable
final class RecentNotes {
    private(set) var notes: [Note] = []
    private(set) var notesByMetadataName: [String: StudioLibraryNote] = [:]
    private(set) var notesByURLPath: [String: StudioLibraryNote] = [:]
    private(set) var allNotes: [StudioLibraryNote] = []
    private(set) var isLoading = false
    private(set) var revision: UInt64 = 0
    private(set) var lastDecodedCount = 0
    @ObservationIgnored private let store: StudioLibraryStore
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pendingReconcile = false
    /// A reconcile wanted only if the library folder moved (`reloadIfLibraryMoved`).
    @ObservationIgnored private var pendingCheck = false
    @ObservationIgnored private var pendingFiles: Set<URL> = []
    @ObservationIgnored private var pendingLimit = false
    /// The last reconcile left notes to `StudioLibraryStore.buildMore`.
    @ObservationIgnored private var unbuilt = false
    /// An asked-for update is being run (not a `buildMore` step).
    @ObservationIgnored private var runsRequest = false
    @ObservationIgnored private var currentWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let isHUDOnly: Bool
    /// `hudOnly`: the store's word that a note older than `notes` exists.
    private var hasOlderInStore = false
    /// The HUD slice's minimum size: `baseHUDLimit`, grown by scrolling back.
    private(set) var hudLimit: Int
    let baseHUDLimit: Int

    /// `limit`: how many newest notes the HUD keeps in full besides today's
    /// (`HUDNoteWindow`). `projection` applies when no `store` is given: the
    /// library's own store, whose full projection is kept between launches
    /// (`StudioLibraryCache`) and built in the background behind the HUD slice,
    /// in steps that every save and HUD page gets in between.
    /// A test gives a store with a cache of its own instead of sharing one file.
    init(limit: Int = HUDNoteWindow.page, projection: StudioLibraryStore.Projection = .full,
         store: StudioLibraryStore? = nil) {
        hudLimit = limit; baseHUDLimit = limit
        let store = store ?? StudioLibraryStore(
            limit: limit, projection: projection,
            cache: projection == .full && !StoragePaths.isTestProcess ? StudioLibraryCache.standard : nil,
            bulkPriority: .utility)
        self.store = store
        isHUDOnly = store.projection == .hudOnly
    }

    /// The library holds notes older than the HUD slice.
    var hasOlderHUDNotes: Bool { isHUDOnly ? hasOlderInStore : notes.count < allNotes.count }

    /// Scrolling back in the HUD: one more page of older notes in full. A call
    /// before the last page has arrived adds nothing.
    func showOlderInHUD() {
        guard hasOlderHUDNotes, notes.count >= hudLimit else { return }
        hudLimit = max(hudLimit, notes.count) + HUDNoteWindow.page
        pendingLimit = true
        drain()
    }

    /// Back to today's notes or the last `baseHUDLimit`.
    func resetHUDWindow() {
        guard hudLimit != baseHUDLimit else { return }
        hudLimit = baseHUDLimit
        pendingLimit = true
        drain()
    }

    /// Repeated requests join one drain. Detached, uncancellable full builds are absent.
    func reload(changedFiles: [URL]? = nil) {
        if let changedFiles { pendingFiles.formUnion(changedFiles) }
        else { pendingReconcile = true }
        drain()
    }

    /// The app came to the front: notes other processes wrote (the web panel,
    /// an agent, the CLI) must appear, but a reconcile is run only if the library
    /// folder moved since the last one (`StudioLibraryStore.libraryMoved`).
    func reloadIfLibraryMoved() {
        pendingCheck = true
        drain(showsLoading: false)
    }

    private func drain(showsLoading: Bool = true) {
        if showsLoading, !isLoading { isLoading = true }
        guard task == nil else { return }
        task = Task {
            while hasRequest || unbuilt {
                var reconcile = pendingReconcile
                let check = pendingCheck
                let files = pendingFiles
                let limit = pendingLimit ? hudLimit : nil
                pendingReconcile = false; pendingCheck = false; pendingFiles.removeAll(); pendingLimit = false
                runsRequest = true
                if !reconcile, check { reconcile = await store.libraryMoved() }
                let snapshot: StudioLibraryStore.Snapshot
                var step = false
                if reconcile || !files.isEmpty || limit != nil {
                    if !isLoading { isLoading = true }
                    snapshot = await store.update(changedFiles: reconcile ? nil : files, limit: limit,
                                                  preview: { [weak self] snapshot in
                        await self?.publishPreview(snapshot)
                    })
                } else if hasRequest {
                    continue
                } else if unbuilt {
                    // Every request so far is done; the rest of the library is not.
                    runsRequest = false
                    resumeCurrentWaiters()
                    snapshot = await store.buildMore()
                    step = true
                } else {
                    continue
                }
                unbuilt = snapshot.unbuilt > 0
                if snapshot.entriesChanged {
                    allNotes = snapshot.entries
                    notesByURLPath = snapshot.notesByURLPath
                    notesByMetadataName = snapshot.notesByMetadataName
                }
                // A step seldom moves the HUD: the slice was built first.
                if !step || notes != snapshot.recent { notes = snapshot.recent }
                if isHUDOnly, hasOlderInStore != snapshot.hasOlder { hasOlderInStore = snapshot.hasOlder }
                // A step adds to what its reconcile built.
                lastDecodedCount = step ? lastDecodedCount + snapshot.decoded : snapshot.decoded
                revision = snapshot.revision
            }
            runsRequest = false
            if isLoading { isLoading = false }
            task = nil
            resumeCurrentWaiters()
        }
    }

    private var hasRequest: Bool { pendingReconcile || pendingCheck || !pendingFiles.isEmpty || pendingLimit }

    private func resumeCurrentWaiters() {
        let waiters = currentWaiters
        currentWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func publishPreview(_ snapshot: StudioLibraryStore.Snapshot) {
        guard allNotes.isEmpty else { return }
        notes = snapshot.recent
        allNotes = snapshot.entries
        notesByURLPath = snapshot.notesByURLPath
        notesByMetadataName = snapshot.notesByMetadataName
    }

    /// Until the whole library is built, including what a reconcile left for later.
    func waitUntilLoaded() async { await task?.value }

    /// Until every reload asked so far is done (a saved note is in the indexes),
    /// without waiting for the rest of a library build.
    func waitUntilCurrent() async {
        guard task != nil, hasRequest || runsRequest else { return }
        await withCheckedContinuation { currentWaiters.append($0) }
    }
}

extension Note {
    /// The note's label wherever Studio lists it (`StudioNoteLabel`).
    var studioTitle: String { StudioNoteLabel.title(of: self) }

    var contentKind: NoteContent.Kind { NoteContent.kind(of: fileURL) }

    /// Which transcript an audio note's text is right now, in the user's words:
    /// the live text until a file run replaces it, then that run's kind.
    var studioTranscriptLabel: String? {
        guard FileStore.isAudioFile(fileURL), insertableText != nil else { return nil }
        guard let provider = transcriptionProvider, !provider.isEmpty else { return "живой текст" }
        switch TranscriptKind.ofProvider(provider) {
        case .local: return "локальная"
        case .cloud: return "облачная"
        case .realtime, nil: return nil
        }
    }

    var hasFileTranscript: Bool { TranscriptKind.ofProvider(transcriptionProvider) != nil }

    /// Quiet type glyph for a saved note; red stays reserved for "recording now".
    var studioKindIcon: String { StudioNoteLabel.icon(contentKind) }
}

/// How Studio names a note wherever it lists one (HUD rows, the note list):
/// a literal preview of its text, else «тип · время». Never a title, never a
/// model-made card. The kind is `NoteContent`'s one table.
enum StudioNoteLabel {
    static func typeName(_ kind: NoteContent.Kind) -> String {
        switch kind {
        case .audio: "Аудиозапись"
        case .image: "Изображение"
        case .text: "Заметка"
        case .pdf, .document: "Документ"
        }
    }

    static func icon(_ kind: NoteContent.Kind) -> String {
        switch kind {
        case .audio: "mic.fill"
        case .image: "photo"
        case .text: "text.alignleft"
        case .pdf: "doc.richtext"
        case .document: "doc"
        }
    }

    /// «Аудиозапись · 14:05»: a note without text to show.
    static func fallback(kind: NoteContent.Kind, date: Date) -> String {
        "\(typeName(kind)) · \(date.formatted(date: .omitted, time: .shortened))"
    }

    static func title(of note: Note) -> String {
        note.displayTitle(fallback: fallback(kind: note.contentKind, date: note.absoluteDate))
    }

    /// How many characters at the start of `title` (a flattened preview of `text`,
    /// `title(of:)`) are the text's first line when that line is a Markdown heading;
    /// 0 when it is not one or the title is not that preview (a fallback label).
    static func headingLength(text: String, title: String) -> Int {
        let body = text.drop(while: \.isWhitespace)
        // A heading as the Markdown reader takes it: 1–6 `#`, then a space.
        let marks = body.prefix { $0 == "#" }
        guard (1...6).contains(marks.count), let after = body.dropFirst(marks.count).first,
              after.isWhitespace, !after.isNewline else { return 0 }
        let line = body.prefix { !$0.isNewline }
        let flat = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var shared = 0
        for (a, b) in zip(flat, title) {
            guard a == b else { break }
            shared += 1
        }
        // The whole heading, or a heading the title's length cut (`…` follows).
        guard shared == flat.count || (shared > 0 && shared == title.count - 1 && title.last == "…") else { return 0 }
        return shared
    }

    /// The list's preview of a title: the heading part (`headLength`) bold without
    /// its `#`, and `**…**` bold wherever both marks are in the preview. Only the
    /// look changes: the words are the title's.
    static func listPreview(_ title: String, headLength: Int) -> AttributedString {
        let cut = min(max(headLength, 0), title.count)
        guard cut > 0 else { return inline(title) }
        let head = title.prefix(cut).drop { $0 == "#" }.drop(while: \.isWhitespace)
        let rest = title.dropFirst(cut).drop(while: \.isWhitespace)
        var result = inline(String(head))
        for run in result.runs { result[run.range].inlinePresentationIntent = .stronglyEmphasized }
        if !rest.isEmpty {
            // A preview cut inside the heading ends in `…` right after it.
            if !head.isEmpty, rest.first != "…" { result += AttributedString(" ") }
            result += inline(String(rest))
        }
        return result
    }

    /// `**…**` pairs bold; an unpaired mark (a preview cut inside one) stays as typed.
    private static func inline(_ text: String) -> AttributedString {
        let parts = text.components(separatedBy: "**")
        guard parts.count >= 3 else { return AttributedString(text) }
        var result = AttributedString()
        for (index, part) in parts.enumerated() {
            let bold = index % 2 == 1
            if bold && index == parts.count - 1 {
                // No closing mark: the opening one is text.
                result += AttributedString("**" + part)
                continue
            }
            var piece = AttributedString(part)
            if bold { piece.inlinePresentationIntent = .stronglyEmphasized }
            result += piece
        }
        return result
    }
}
