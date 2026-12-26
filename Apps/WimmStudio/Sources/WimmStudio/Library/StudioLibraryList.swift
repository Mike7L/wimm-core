import Foundation
import WimmDomain
import WimmInfrastructure

/// An open view of a folder of notes with the rows it has told so far, kept, sorted and indexed off the main thread.
/// Its owner makes one call after another.
actor StudioLibraryList {
    struct Notes: Sendable {
        /// Oldest first.
        var all: [StudioLibraryNote] = []
        var byURLPath: [String: StudioLibraryNote] = [:]
        var byMetadataName: [String: StudioLibraryNote] = [:]
    }

    private let folder: LibraryView.Folder
    private let keep: LibraryView.Keep
    private var view: LibraryView?
    private var path = ""
    private var rows: [String: StudioLibraryNote] = [:]
    /// Rows of the view before this one, which this one has not told yet. They stay until it has read everything.
    private var untold: Set<String> = []
    /// The library was read whole once. Until then the windows show a part of it: at a low priority a busy Mac
    /// took over a minute (2026-12-26).
    private var isWhole = false
    /// Rows that came, changed or went since `notes` was last asked for.
    private(set) var news = 0

    init(folder: LibraryView.Folder = .recordings, keep: LibraryView.Keep = .all) { self.folder = folder; self.keep = keep }

    /// The first call has to be `.all`: naming files lists nothing.
    func look(_ ask: LibraryView.Ask, newest: LibraryView.Newest? = nil) async throws -> LibraryView.Answer {
        let view = try view ?? LibraryView(folder: folder, keep: keep, isKept: folder == .recordings && keep == .all)
        if self.view == nil { self.view = view; path = StudioNotePath.folder(folder) }
        do {
            let answer = try await view.look(ask == .step && !isWhole ? .hurry : ask, newest: newest)
            if answer.left == 0 { isWhole = true }
            for name in answer.gone where rows.removeValue(forKey: name) != nil { news += 1 }
            // A file that was rewritten is told again even when its row reads the same.
            for row in answer.rows {
                untold.remove(row.file)
                guard rows[row.file]?.row != row else { continue }
                rows[row.file] = StudioLibraryNote(row, in: path)
                news += 1
            }
            if answer.left == 0, !untold.isEmpty {
                for name in untold where rows.removeValue(forKey: name) != nil { news += 1 }
                untold = []
            }
            return answer
        } catch let error as NoteReadError where error.endsView {
            self.view = nil
            untold = Set(rows.keys)
            throw error
        }
    }

    func notes() -> Notes {
        news = 0
        let all = rows.values.sorted { $0.absoluteDate == $1.absoluteDate ? $0.fileName < $1.fileName : $0.absoluteDate < $1.absoluteDate }
        return Notes(all: all, byURLPath: StudioNoteLink.index(all), byMetadataName: StudioNoteLink.indexByMetadataName(all))
    }
}
