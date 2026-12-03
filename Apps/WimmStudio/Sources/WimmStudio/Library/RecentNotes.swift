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
    @ObservationIgnored private var pendingFiles: Set<URL> = []
    @ObservationIgnored private var pendingLimit = false
    @ObservationIgnored private let isHUDOnly: Bool
    /// `hudOnly`: the store's word that a note older than `notes` exists.
    private var hasOlderInStore = false
    /// The HUD slice's minimum size: `baseHUDLimit`, grown by scrolling back.
    private(set) var hudLimit: Int
    let baseHUDLimit: Int

    /// `limit`: how many newest notes the HUD keeps in full besides today's
    /// (`HUDNoteWindow`). `projection` applies when no `store` is given.
    init(limit: Int = HUDNoteWindow.page, projection: StudioLibraryStore.Projection = .full,
         store: StudioLibraryStore? = nil) {
        hudLimit = limit; baseHUDLimit = limit
        let store = store ?? StudioLibraryStore(limit: limit, projection: projection)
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

    private func drain() {
        guard task == nil else { return }
        isLoading = true
        task = Task {
            while pendingReconcile || !pendingFiles.isEmpty || pendingLimit {
                let reconcile = pendingReconcile
                let files = pendingFiles
                let limit = pendingLimit ? hudLimit : nil
                pendingReconcile = false; pendingFiles.removeAll(); pendingLimit = false
                let snapshot = await store.update(changedFiles: reconcile ? nil : files, limit: limit,
                                                  preview: { [weak self] snapshot in
                    await self?.publishPreview(snapshot)
                })
                if snapshot.entriesChanged {
                    allNotes = snapshot.entries
                    notesByURLPath = snapshot.notesByURLPath
                    notesByMetadataName = snapshot.notesByMetadataName
                }
                notes = snapshot.recent
                if isHUDOnly, hasOlderInStore != snapshot.hasOlder { hasOlderInStore = snapshot.hasOlder }
                lastDecodedCount = snapshot.decoded
                revision = snapshot.revision
            }
            isLoading = false; task = nil
        }
    }

    private func publishPreview(_ snapshot: StudioLibraryStore.Snapshot) {
        guard allNotes.isEmpty else { return }
        notes = snapshot.recent
        allNotes = snapshot.entries
        notesByURLPath = snapshot.notesByURLPath
        notesByMetadataName = snapshot.notesByMetadataName
    }

    func waitUntilLoaded() async { await task?.value }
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
}
