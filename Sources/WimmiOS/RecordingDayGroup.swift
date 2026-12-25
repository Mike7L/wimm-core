#if os(iOS)
    import Foundation
    import WimmDocumentUI
    import WimmInfrastructure

    /// What the filters above the list go by.
    struct RecordingFacets: Sendable, Equatable {
        enum Kind: Sendable, Equatable { case voice, photo, scan, text, chat }
        let kind: Kind
        /// An audio note without a file run.
        let needsRun: Bool

        init(kind: Kind, needsRun: Bool) {
            self.kind = kind
            self.needsRun = needsRun
        }

        init(_ row: LibraryRow) {
            needsRun = row.needsRun
            kind = switch row.kind {
            case .audio: .voice
            case .image: .photo
            case .pdf: .scan
            case .text, .document: row.isChat ? .chat : .text
            }
        }
    }

    /// The kind filter above the list.
    enum RecordingFilter: Hashable, Sendable, CaseIterable {
        case all, voice, photo, scan, text, chat, untranscribed

        func admits(_ facets: RecordingFacets) -> Bool {
            switch self {
            case .all: true
            case .voice: facets.kind == .voice
            case .photo: facets.kind == .photo
            case .scan: facets.kind == .scan
            case .text: facets.kind == .text
            case .chat: facets.kind == .chat
            case .untranscribed: facets.needsRun
            }
        }

        /// The same for the core, which then counts a page of these.
        var only: LibraryView.Only {
            switch self {
            case .all: .all
            case .voice: .voice
            case .photo: .photo
            case .scan: .scan
            case .text: .text
            case .chat: .chat
            case .untranscribed: .untranscribed
            }
        }
    }

    /// One row of the list: a note, or photos next to each other (display only).
    enum RecordingListRow: Identifiable, Sendable {
        case note(Recording)
        case photos([Recording])

        var id: String {
            switch self {
            case .note(let recording): recording.id
            case .photos(let run): "run-" + run[0].id
            }
        }
    }

    struct RecordingsRefreshKey: Equatable, Sendable {
        let query: String
        let revision: UInt64
        let filter: RecordingFilter
        let groupsPhotos: Bool
    }

    struct RecordingDayGroup: Identifiable, Sendable {
        /// Start of the day; also the section identity.
        let id: Date
        let rows: [RecordingListRow]

        /// The day less one row; nil when nothing is left of it.
        func without(_ row: String) -> RecordingDayGroup? {
            let left = rows.filter { $0.id != row }
            return left.isEmpty ? nil : RecordingDayGroup(id: id, rows: left)
        }

        /// The recordings that the filter admits, and of those the `found` ones, by day, newest day
        /// first, keeping the list's order inside a day. Nil when the caller's task was cancelled.
        /// `@concurrent`: a long list is not sorted into days on the main thread.
        @concurrent static func groups(_ recordings: [Recording], filter: RecordingFilter, found: Set<String>?,
                                       groupsPhotos: Bool) async -> [RecordingDayGroup]? {
            let calendar = Calendar.current
            var byDay: [Date: [Recording]] = [:]
            for (index, recording) in recordings.enumerated() {
                if index & 255 == 0, Task.isCancelled { return nil }
                guard filter.admits(recording.facets), found?.contains(recording.id) != false else { continue }
                byDay[calendar.startOfDay(for: recording.timestamp), default: []].append(recording)
            }
            return byDay.sorted { $0.key > $1.key }.map { day, items in
                guard groupsPhotos else { return RecordingDayGroup(id: day, rows: items.map { .note($0) }) }
                let rows = PhotoRuns.rows(items) { $0.facets.kind == .photo }.map { row -> RecordingListRow in
                    switch row {
                    case .single(let recording): .note(recording)
                    case .run(let run): .photos(run)
                    }
                }
                return RecordingDayGroup(id: day, rows: rows)
            }
        }
    }
#endif
