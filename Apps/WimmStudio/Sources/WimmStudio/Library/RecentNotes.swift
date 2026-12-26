import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

/// The library as Studio's windows show it: a row of every note, and the newest ones in full for the HUD. The core reads
/// and orders them (`LibraryView`); this asks it, one request at a time, and hands the answers to the screen.
@MainActor @Observable
final class RecentNotes {
    /// How many older notes the HUD shows more of at a time.
    static let page = 30
    /// SwiftUI compares the whole list with every change, so the rest of the library comes in lots.
    private static let lot = 2048

    /// The newest notes in full, oldest first: today's, at least `hudLimit`.
    private(set) var notes: [LibraryNote] = []
    /// Oldest first. Empty, like both indexes, when only the newest are kept.
    private(set) var allNotes: [StudioLibraryNote] = []
    private(set) var notesByMetadataName: [String: StudioLibraryNote] = [:]
    private(set) var notesByURLPath: [String: StudioLibraryNote] = [:]
    private(set) var isLoading = false
    /// Why the notes on the screen may be old or missing; nil once a request has gone through again.
    private(set) var errorMessage: String?
    private(set) var revision: UInt64 = 0
    /// The library holds notes older than `notes`.
    private(set) var hasOlderHUDNotes = false
    /// The least number of `notes`: `baseHUDLimit`, grown by scrolling back.
    private(set) var hudLimit: Int
    let baseHUDLimit: Int

    @ObservationIgnored private let list: StudioLibraryList
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The first listing, when it was started before anybody asked.
    @ObservationIgnored private var early: Task<LibraryView.Answer, Error>?
    /// At first, and after a failure, which may have lost the names of changed files.
    @ObservationIgnored private var mustList = true
    @ObservationIgnored private var pendingReload = false
    @ObservationIgnored private var pendingCheck = false
    @ObservationIgnored private var pendingFiles: Set<String> = []
    @ObservationIgnored private var pendingLimit = false
    /// Notes that the core has not read yet.
    @ObservationIgnored private var unread = 0
    /// What was asked for is being read, not the rest of the library.
    @ObservationIgnored private var runsRequest = false
    @ObservationIgnored private var currentWaiters: [CheckedContinuation<Void, Never>] = []
    /// Of the first reading, until the whole library is on the screen: what a slow start is told by in the log.
    @ObservationIgnored private var started: ContinuousClock.Instant? = .now
    @ObservationIgnored private var firstShown: Duration?

    /// `keep: .newest` for a light Studio, which has no list.
    init(limit: Int = RecentNotes.page, keep: LibraryView.Keep = .all) {
        hudLimit = limit; baseHUDLimit = limit
        list = StudioLibraryList(keep: keep)
    }

    /// Starts reading while the app still builds its windows. Every other request waits for the main thread, which is busy
    /// with them for the first second or two.
    func listEarly() {
        guard mustList, task == nil, early == nil else { return }
        let list = list, newest = wantedNewest
        early = Task.detached(priority: .userInitiated) { try await list.look(.all, newest: newest) }
    }

    private var wantedNewest: LibraryView.Newest { .init(least: hudLimit, since: Calendar.current.startOfDay(for: Date())) }

    /// Scrolling back in the HUD: one more page of older notes. A call before the last page has arrived adds nothing.
    func showOlderInHUD() {
        guard hasOlderHUDNotes, notes.count >= hudLimit else { return }
        hudLimit = max(hudLimit, notes.count) + Self.page
        pendingLimit = true
        drain()
    }

    func resetHUDWindow() {
        guard hudLimit != baseHUDLimit else { return }
        hudLimit = baseHUDLimit
        pendingLimit = true
        drain()
    }

    /// Requests made while one is running are joined.
    func reload(changedFiles: [URL]? = nil) {
        if let changedFiles { pendingFiles.formUnion(changedFiles.map(\.lastPathComponent)) }
        else { pendingReload = true }
        drain()
    }

    /// The app came to the front: other programs (the web panel, an agent, the CLI) may have written notes.
    func reloadIfLibraryMoved() {
        pendingCheck = true
        drain(showsLoading: false)
    }

    private var hasRequest: Bool { pendingReload || pendingCheck || !pendingFiles.isEmpty || pendingLimit }

    private func drain(showsLoading: Bool = true) {
        if showsLoading, !isLoading { isLoading = true }
        guard task == nil else { return }
        task = Task {
            var failure: String?
            while hasRequest || unread > 0 {
                // Whoever waits for a saved note does not wait for the rest of the library.
                if !hasRequest { runsRequest = false; resumeCurrentWaiters() }
                do {
                    try await turn()
                    failure = nil
                } catch {
                    log("[Notes] library failed: \((error as? NoteReadError)?.code ?? "unreadable answer")")
                    failure = error.localizedDescription
                    // A note saved during the call has not been asked for yet: one listing more, then no other try.
                    let wasListing = mustList
                    mustList = true
                    if wasListing || !hasRequest { break }
                }
            }
            if errorMessage != failure { errorMessage = failure }
            runsRequest = false
            if isLoading { isLoading = false }
            task = nil
            resumeCurrentWaiters()
        }
    }

    /// One call of the core. A request gets in before the next step through the rest of the library.
    private func turn() async throws {
        let ask = nextAsk()
        if ask != .step { runsRequest = true }
        if ask != .moved, !isLoading { isLoading = true }
        let answer: LibraryView.Answer
        if ask == .all, let early {
            self.early = nil
            // It is older than the request: what was written in between has moved the folder.
            pendingCheck = true
            answer = try await early.value
        } else {
            answer = try await list.look(ask, newest: wantedNewest)
        }
        if ask == .all { mustList = false }
        unread = answer.left
        let news = await list.news
        let shown = news > 0 && (ask != .step || news >= Self.lot || unread == 0) ? await list.notes() : nil
        if let shown {
            allNotes = shown.all
            notesByURLPath = shown.byURLPath
            notesByMetadataName = shown.byMetadataName
        }
        if let newest = answer.newest { notes = newest.reversed() }
        if let hasOlder = answer.hasOlder, hasOlder != hasOlderHUDNotes { hasOlderHUDNotes = hasOlder }
        if shown != nil || answer.newest != nil { revision &+= 1 }
        logStart()
    }

    private func logStart() {
        guard let started else { return }
        let elapsed = ContinuousClock.now - started
        if firstShown == nil { firstShown = elapsed }
        guard unread == 0, let firstShown else { return }
        self.started = nil
        let seconds = { (time: Duration) in String(format: "%.1f", time / .seconds(1)) }
        log("[Notes] library_loaded notes=\(allNotes.count) first=\(seconds(firstShown))s all=\(seconds(elapsed))s")
    }

    private func nextAsk() -> LibraryView.Ask {
        // Every call asks for as many of the newest as are wanted now.
        let isLimitAsked = pendingLimit
        pendingLimit = false
        if pendingReload || mustList {
            // A listing leaves older notes for later, but whoever named a file waits for it: that is the next call.
            pendingReload = false; pendingCheck = false
            return .all
        }
        if !pendingFiles.isEmpty {
            defer { pendingFiles.removeAll() }
            return .files(pendingFiles.sorted())
        }
        if pendingCheck { pendingCheck = false; return .moved }
        return isLimitAsked ? .files([]) : .step
    }

    private func resumeCurrentWaiters() {
        let waiters = currentWaiters
        currentWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Until the whole library is read.
    func waitUntilLoaded() async { await task?.value }

    /// Until every request made so far is done (a saved note is in the indexes), without waiting for the rest of the library.
    func waitUntilCurrent() async {
        guard task != nil, hasRequest || runsRequest else { return }
        await withCheckedContinuation { currentWaiters.append($0) }
    }
}

extension LibraryNote {
    var fileURL: URL { StudioNotePath.url(StudioNotePath.folder(.recordings), file) }

    /// The note's label wherever Studio lists it.
    var studioTitle: String { preview ?? StudioNoteLabel.fallback(kind: kind, date: date) }

    /// What ⌥V pastes; nil when there is nothing to paste.
    var insertableText: String? { isInsertable ? shownText?.trimmingCharacters(in: .whitespacesAndNewlines) : nil }

    /// Which transcript a recording's text is right now, in the user's words: the live text until a file run replaces it.
    var studioTranscriptLabel: String? {
        guard kind == .audio, isInsertable else { return nil }
        switch transcript {
        case .live: return "живой текст"
        case .local: return "локальная"
        case .cloud: return "облачная"
        case .other, nil: return nil
        }
    }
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
