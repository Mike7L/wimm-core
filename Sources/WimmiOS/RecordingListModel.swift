#if os(iOS)
import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

/// Owns the notes tab's page and publications made while it is loading. The core reads the
/// notes (`LibraryView`). Views that read the list observe it directly.
@MainActor @Observable
final class RecordingListModel {
    enum Scope: Equatable, Sendable {
        case browse(RecordingFilter)
        case search
    }

    static let pageSize = 300
    /// SwiftUI compares the whole list at every publication, so a long one grows by this many rows.
    private static let lot = 2_048

    private(set) var scope = Scope.browse(.all)
    private(set) var recordings: [Recording] = [] {
        didSet { revision &+= 1 }
    }
    private(set) var revision: UInt64 = 0
    private(set) var isLoading = true
    /// The rest of the load comes after the recording that is running.
    private(set) var isWaiting = false
    private(set) var hasMore = false
    private(set) var hasChats = false
    /// Why the last load failed. The list then stays as it was.
    private(set) var failure: String?

    @ObservationIgnored private let core: RustCore?
    @ObservationIgnored private let isRecording: @MainActor () -> Bool
    @ObservationIgnored private let isInBackground: @MainActor () -> Bool
    @ObservationIgnored private var view: LibraryView?
    /// Every row the view has told, by file name.
    @ObservationIgnored private var known: [String: Recording] = [:]
    /// A note was read again since the list was last shown: a search looks through more than a row has.
    @ObservationIgnored private var hasNews = false
    /// The listing of the folder that is still owed.
    @ObservationIgnored private var listing: LibraryView.Ask? = .all
    @ObservationIgnored private var lastAnswer: Task<Int, Error>?
    @ObservationIgnored private var limit = pageSize
    @ObservationIgnored private var matchLimit = pageSize
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Notes on their way to Trash: a load that still saw their files must not show them.
    @ObservationIgnored private var leaving = Set<String>()

    init(core: RustCore?, isRecording: @escaping @MainActor () -> Bool = { false },
         isInBackground: @escaping @MainActor () -> Bool = { false }) {
        self.core = core
        self.isRecording = isRecording
        self.isInBackground = isInBackground
    }

    /// After a sync, and when the app comes to the front. `all`: also when the folder looks unchanged.
    func reload(all: Bool = false) async {
        if listing != .all { listing = all ? .all : .moved }
        await load()
    }

    func showMore() async {
        guard hasMore, !isLoading, case .browse(let filter) = scope else { return }
        if filter == .all { limit += Self.pageSize } else { matchLimit += Self.pageSize }
        await load()
    }

    func setScope(_ newScope: Scope) async {
        guard scope != newScope else { return }
        scope = newScope
        matchLimit = Self.pageSize
        await load()
    }

    func recordingEnded() async {
        if isWaiting { await load() }
    }

    /// Notes that were saved, transcribed again, restored or removed appear or go at once, even
    /// during a slow load and beside a recording.
    func publish(at urls: [URL]) async {
        let ids = urls.map(\.lastPathComponent)
        // After a failure a listing finds these too.
        do { _ = try await ask(.files(ids)) } catch { return await reload() }
        var rows = recordings
        for id in ids {
            let index = rows.firstIndex { $0.id == id }
            if let row = known[id], !leaving.contains(id) {
                if let index {
                    rows[index] = row.updating(rows[index])
                } else {
                    rows.insert(row, at: rows.firstIndex { Recording.precedes(row, $0) } ?? rows.endIndex)
                }
            } else if let index {
                rows.remove(at: index)
            }
        }
        publish(rows)
    }

    /// An unchanged list is not compared again on the screen.
    private func publish(_ rows: [Recording]) {
        if rows != recordings || (scope == .search && hasNews) { recordings = rows }
        hasNews = false
    }

    /// Shows a deleted note's row no more, before its files have moved.
    func withdraw(_ id: String) {
        leaving.insert(id)
        if recordings.contains(where: { $0.id == id }) { recordings.removeAll { $0.id == id } }
    }

    /// The move ended, well or not: from here the folder says whether the note is there.
    func publishAfterMoving(_ url: URL) async {
        let id = url.lastPathComponent
        // Until the core has looked, the row is still known, and a load that ends meanwhile would show it.
        _ = try? await ask(.files([id]))
        leaving.remove(id)
        await publish(at: [url])
    }

    /// The shown ones in list order, then those outside the present page.
    func notes(_ ids: Set<String>) -> [Recording] {
        let shown = recordings.filter { ids.contains($0.id) }
        return shown + ids.subtracting(shown.map(\.id)).compactMap { known[$0] }.sorted(by: Recording.precedes)
    }

    /// File names of the notes read so far that hold `query`.
    func find(_ query: String) async throws -> Set<String> {
        let view = try openView()
        do {
            return Set(try await view.find(query).files)
        } catch {
            forget(view, after: error)
            throw error
        }
    }

    /// Every recording without a file run, however old, newest first.
    func untranscribed() async throws -> [Recording] {
        if listing == nil { listing = .moved }
        repeat {
            try Task.checkCancellation()
            if isRecording() { throw CoreRefusal(reason: L10n.iOS.Secretary.recordingFirst) }
        } while try await ask(listing ?? .step, only: .untranscribed) > 0 || listing != nil
        return known.values.filter(\.facets.needsRun).sorted(by: Recording.precedes)
    }

    /// Asked of the files as they are now.
    func needsRun(_ url: URL) async throws -> Bool {
        _ = try await ask(.files([url.lastPathComponent]))
        return known[url.lastPathComponent]?.facets.needsRun == true
    }

    private func load() async {
        loadTask?.cancel()
        isLoading = true
        isWaiting = false
        let task = Task {
            do {
                let isComplete = try await read()
                guard !Task.isCancelled else { return }
                failure = nil
                isLoading = !isComplete
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
                isLoading = false
            }
        }
        loadTask = task
        await task.value
    }

    /// Reads what the scope shows. A newer load takes over between two answers. False: the rest is owed.
    private func read() async throws -> Bool {
        var shown = known.count
        while true {
            let isBeside = isRecording(), isPaused = isBeside || isInBackground()
            var rows: Int?, only = LibraryView.Only.all
            if case .browse(let filter) = scope {
                // One more than the page says whether there is another. The core still counts those that leave.
                rows = (filter == .all ? limit : matchLimit) + 1 + leaving.count
                only = filter.only
            }
            // Listing and reading a library in the background, or beside a recording, is the CPU burst
            // iOS kills the app for. Its end, and the return to the app, load the rest.
            let left = try await ask(isPaused ? .files([]) : listing ?? .step, rows: rows, only: only)
            guard !Task.isCancelled else { return false }
            if left == 0, listing == nil {
                show()
                return true
            }
            if isPaused {
                show(isPart: true)
                isWaiting = isBeside
                return false
            }
            // The first screen at once, then in lots.
            if recordings.count < 128 || known.count - shown >= Self.lot {
                show(isPart: true)
                shown = known.count
            }
        }
    }

    private func show(isPart: Bool = false) {
        var rows = known.values.filter { !leaving.contains($0.id) }.sorted(by: Recording.precedes)
        let hasMore: Bool
        if case .browse(let filter) = scope {
            let page = filter == .all ? limit : matchLimit
            var index = 0, matches = 0
            // The newest page stays beside an older match: a note's neighbours are looked for in it.
            rows = rows.filter { row in
                defer { index += 1 }
                guard filter.admits(row.facets) else { return index < limit }
                matches += 1
                return index < limit || matches <= page
            }
            hasMore = matches > page
        } else {
            hasMore = false
        }
        // After a failure the rows are told anew: the list never shrinks to the first of them.
        if isPart, rows.count < recordings.count { return }
        publish(rows)
        self.hasMore = hasMore
        let hasChats = known.values.contains { $0.facets.kind == .chat }
        if hasChats != self.hasChats { self.hasChats = hasChats }
    }

    // MARK: - The core

    /// Asks after the answer before: each one tells only what is new since that, so none may be
    /// overtaken, and none is lost when its load is cancelled. Returns how many notes are left to read.
    private func ask(_ ask: LibraryView.Ask, rows: Int? = nil, only: LibraryView.Only = .all) async throws -> Int {
        if ask == listing { listing = nil }
        let before = lastAnswer
        let task = Task {
            _ = await before?.result
            do {
                let view = try openView()
                do {
                    return apply(try await view.look(ask, rows: rows, only: only))
                } catch {
                    forget(view, after: error)
                    throw error
                }
            } catch {
                if ask == .all || (ask == .moved && listing == nil) { listing = ask }
                throw error
            }
        }
        lastAnswer = task
        return try await task.value
    }

    private func apply(_ answer: LibraryView.Answer) -> Int {
        let folder = FileStore.recordingsDirectory()
        for row in answer.rows { known[row.file] = Recording(row, in: folder) }
        for file in answer.gone { known[file] = nil }
        if !answer.rows.isEmpty || !answer.gone.isEmpty { hasNews = true }
        return answer.left
    }

    private func openView() throws -> LibraryView {
        if let view { return view }
        let opened = try LibraryView(core: core, isSearched: true)
        view = opened
        return opened
    }

    private func forget(_ failed: LibraryView, after error: Error) {
        guard view === failed, (error as? NoteReadError)?.endsView == true else { return }
        view = nil
        known = [:]
        listing = .all
    }
}
#endif
