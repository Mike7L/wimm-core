#if os(iOS)
    import Foundation
    import WimmDocumentUI
    import WimmDomain
    import WimmInfrastructure

    /// What the list needs to know about a note beyond `Recording`, read from
    /// its file and sidecar once per change of the sidecar.
    struct RecordingFacets: Sendable, Equatable {
        enum Kind: Sendable, Equatable { case voice, photo, scan, text, chat }
        let kind: Kind
        /// An audio note without a file run (`TranscriptRuns.needsFileRun`).
        let needsRun: Bool

        static let unknown = RecordingFacets(kind: .text, needsRun: false)

        static func read(_ url: URL) -> RecordingFacets {
            let sidecar = FileStore.metadataURL(forRecordingURL: url)
            let meta = (try? Data(contentsOf: sidecar))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            return read(url, sidecar: meta)
        }

        /// The same, from a sidecar the caller has already parsed (`[:]` when none).
        static func read(_ url: URL, sidecar meta: [String: Any]) -> RecordingFacets {
            switch NoteContent.kind(of: url) {
            case .audio:
                return RecordingFacets(kind: .voice, needsRun: TranscriptRuns.needsFileRun(file: url, sidecar: meta))
            case .image: return RecordingFacets(kind: .photo, needsRun: false)
            case .pdf: return RecordingFacets(kind: .scan, needsRun: false)
            case .text: return RecordingFacets(kind: SessionJournal.isJournal(url, sidecar: meta) ? .chat : .text, needsRun: false)
            case .document: return RecordingFacets(kind: .text, needsRun: false)
            }
        }
    }

    /// The kind filter above the list.
    enum RecordingFilter: Hashable, Sendable, CaseIterable {
        case all, voice, photo, scan, text, chat, untranscribed

        /// Scan only beyond the ordinary page. Most filters need no disk
        /// reads. Only ambiguous candidates need a sidecar or journal header.
        func olderMatches(in urls: ArraySlice<URL>, limit: Int) -> (urls: [URL], more: Bool, chats: Bool) {
            var matches: [URL] = []
            var chats = false
            for url in urls {
                if Task.isCancelled { break }
                let matchesFilter: Bool
                switch (self, NoteContent.kind(of: url)) {
                case (.voice, .audio), (.photo, .image), (.scan, .pdf), (.text, .document), (.all, _):
                    matchesFilter = true
                case (.untranscribed, .audio), (.text, .text), (.chat, .text):
                    let facets = RecordingFacets.read(url)
                    chats = chats || facets.kind == .chat
                    matchesFilter = admits(facets)
                default:
                    matchesFilter = false
                }
                guard matchesFilter else { continue }
                if matches.count == limit { return (matches, true, chats) }
                matches.append(url)
            }
            return (matches, false, chats)
        }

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

    struct RecordingDayGroup: Identifiable, Sendable {
        /// Start of the day; also the section identity.
        let id: Date
        let rows: [RecordingListRow]
    }

    struct RecordingsRefreshKey: Equatable, Sendable {
        let query: String
        let revision: UInt64
        let filter: RecordingFilter
        let groupsPhotos: Bool
    }

    struct RecordingListResult: Sendable {
        let groups: [RecordingDayGroup]
        let facets: [String: RecordingFacets]
        let matchCount: Int
        let hasChats: Bool
    }

    /// The iPhone list's literal, case-insensitive search. Each recording's
    /// searchable fields are folded once per `recordingsRevision`, so a
    /// keystroke is a plain substring scan instead of a locale-aware compare
    /// of every note's full text on the main thread.
    actor RecordingSearchIndex {
        private var revision: UInt64?
        private var haystacks: [String] = []
        /// Folded fields by note id, with the fields they were folded from: a new
        /// revision refolds only the rows whose text changed.
        private var haystackCache: [String: Folded] = [:]
        /// Facets by note id, with the sidecar date they were read at (rows a
        /// list load did not build carry no facets of their own).
        private var facetCache: [String: (facets: RecordingFacets, stamp: Date?)] = [:]

        private struct Folded {
            let title: String
            let summary: String?
            let refined: String?
            let haystack: String

            /// Strings shared with the row compare by storage first, so an
            /// unchanged row costs no character comparison.
            func folds(_ recording: Recording) -> Bool {
                title == recording.titlePreview && summary == recording.note?.summary
                    && refined == recording.note?.refined_text
            }
        }

        /// Same folding as Reader's `ReaderSearchCorpus.normalize`.
        nonisolated static func normalize(_ text: String) -> String {
            DocumentSearch.normalize(text)
        }

        /// Fields joined by NUL so a query never matches across two fields.
        private static func haystack(for recording: Recording) -> String {
            var fields = [recording.titlePreview]
            if let note = recording.note {
                fields.append(note.summary)
                if let refined = note.refined_text { fields.append(refined) }
            }
            fields.append(recording.id)
            var folded = normalize(fields.joined(separator: "\u{0}"))
            folded.makeContiguousUTF8()
            return folded
        }

        private static func stamp(_ url: URL) -> Date? {
            let sidecar = FileStore.metadataURL(forRecordingURL: url)
            return (try? sidecar.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }

        /// Facets for every recording: the row's own from its list load, else
        /// read from the sidecar, again only where the sidecar changed.
        private func refreshFacets(_ recordings: [Recording]) -> [String: RecordingFacets]? {
            var result: [String: RecordingFacets] = [:]
            result.reserveCapacity(recordings.count)
            var cache: [String: (facets: RecordingFacets, stamp: Date?)] = [:]
            for (index, recording) in recordings.enumerated() {
                if index & 255 == 0, Task.isCancelled { return nil }
                if let facets = recording.facets {
                    result[recording.id] = facets
                    continue
                }
                let stamp = Self.stamp(recording.fileURL)
                if let cached = facetCache[recording.id], cached.stamp == stamp {
                    cache[recording.id] = cached
                } else {
                    cache[recording.id] = (RecordingFacets.read(recording.fileURL), stamp)
                }
                result[recording.id] = cache[recording.id]?.facets
            }
            facetCache = cache
            return result
        }

        /// Matching recordings grouped by day, newest day first, keeping the
        /// list's order inside a day. Nil when the caller's task was cancelled.
        func groups(recordings: [Recording], key: RecordingsRefreshKey) -> RecordingListResult? {
            guard let facets = refreshFacets(recordings) else { return nil }
            let query = key.query
            var matches: [Recording] = []
            if !query.isEmpty, revision != key.revision || haystacks.count != recordings.count {
                var built: [String] = []
                built.reserveCapacity(recordings.count)
                var cache: [String: Folded] = [:]
                cache.reserveCapacity(recordings.count)
                for (index, recording) in recordings.enumerated() {
                    if index & 255 == 0, Task.isCancelled { return nil }
                    let folded: Folded
                    if let cached = haystackCache[recording.id], cached.folds(recording) {
                        folded = cached
                    } else {
                        folded = Folded(title: recording.titlePreview, summary: recording.note?.summary,
                                        refined: recording.note?.refined_text,
                                        haystack: Self.haystack(for: recording))
                    }
                    cache[recording.id] = folded
                    built.append(folded.haystack)
                }
                haystacks = built
                haystackCache = cache
                revision = key.revision
            }
            for (index, recording) in recordings.enumerated() {
                if index & 255 == 0, Task.isCancelled { return nil }
                guard key.filter.admits(facets[recording.id] ?? .unknown) else { continue }
                if !query.isEmpty, !haystacks[index].contains(query) { continue }
                matches.append(recording)
            }
            if Task.isCancelled { return nil }
            let calendar = Calendar.current
            var order: [Date] = []
            var byDay: [Date: [Recording]] = [:]
            for recording in matches {
                let day = calendar.startOfDay(for: recording.timestamp)
                if byDay[day] == nil { order.append(day) }
                byDay[day, default: []].append(recording)
            }
            let groups = order.sorted(by: >).map { day -> RecordingDayGroup in
                let items = byDay[day] ?? []
                guard key.groupsPhotos else { return RecordingDayGroup(id: day, rows: items.map { .note($0) }) }
                let rows = PhotoRuns.rows(items) { facets[$0.id]?.kind == .photo }.map { row -> RecordingListRow in
                    switch row {
                    case .single(let recording): .note(recording)
                    case .run(let run): .photos(run)
                    }
                }
                return RecordingDayGroup(id: day, rows: rows)
            }
            return RecordingListResult(
                groups: groups, facets: facets, matchCount: matches.count,
                hasChats: facets.values.contains { $0.kind == .chat })
        }
    }
#endif
