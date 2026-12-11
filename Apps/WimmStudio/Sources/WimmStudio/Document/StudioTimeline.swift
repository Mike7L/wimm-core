import Foundation
import WimmDomain
import WimmInfrastructure

/// The «Таймлайн» panel's content: the library in buckets of one zoom step,
/// newest first, with calibrated reading speed (700 chars/min) and a 10-second
/// duration for images without text.
struct StudioTimeline: Sendable {
    enum Zoom: Int, CaseIterable, Comparable, Sendable {
        case day, week, month, year

        var label: String {
            switch self {
            case .day: "День"
            case .week: "Нед."
            case .month: "Мес."
            case .year: "Год"
            }
        }

        var component: Calendar.Component {
            switch self {
            case .day: .day
            case .week: .weekOfYear
            case .month: .month
            case .year: .year
            }
        }

        var sectionComponent: Calendar.Component? {
            switch self {
            case .day, .week: .month
            case .month: .year
            case .year: nil
            }
        }

        var showsIndividualNotes: Bool { self <= .week }

        static func < (lhs: Zoom, rhs: Zoom) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    enum Kind: String, CaseIterable, Sendable {
        case voice, text, pdf, image

        var title: String {
            switch self {
            case .voice: "голос"
            case .text: "текст"
            case .pdf: "PDF"
            case .image: "фото"
            }
        }

        static func classify(_ note: Note) -> Kind {
            let ext = note.fileURL.pathExtension.lowercased()
            if FileStore.isAudioFile(note.fileURL) { return .voice }
            if ext == "pdf" { return .pdf }
            if ["heic", "jpg", "jpeg", "png", "gif", "webp", "tiff"].contains(ext) { return .image }
            return .text
        }
    }

    struct Segment: Identifiable, Sendable {
        let note: StudioLibraryNote
        let kind: Kind
        let minutes: Double
        let isCited: Bool
        var id: UUID { note.id }
    }

    struct Group: Identifiable, Sendable {
        let kind: Kind
        let isCited: Bool
        let segments: [Segment]
        var id: String { "\(kind.rawValue)-\(isCited)" }
        var minutes: Double { segments.reduce(0) { $0 + $1.minutes } }
    }

    struct Bucket: Identifiable, Sendable {
        let start: Date
        let section: Date?
        let segments: [Segment]
        let groups: [Group]
        var id: Date { start }
        var minutes: Double { segments.reduce(0) { $0 + $1.minutes } }
        var citedCount: Int { segments.filter(\.isCited).count }
        /// The day a click on the bucket shows in the note list: its newest
        /// note's, so a week, month or year opens the list at its top
        /// (the list is newest first).
        var revealDate: Date { segments.map(\.note.absoluteDate).max() ?? start }
    }

    /// Calibrated reading speed: 700 characters per minute (~110–120 words/min).
    static let charactersPerMinute = 700.0
    /// A picture without text is 10 seconds (`10 / 60` of a minute).
    static let textlessImageMinutes = 10.0 / 60.0
    /// Minimum clickable floor for tiny text notes (10 seconds).
    static let minimumMinutes = 10.0 / 60.0

    let buckets: [Bucket]
    let longestBucketMinutes: Double
    let longestBucketCount: Int
    let totalCount: Int
    let citedCount: Int

    init(notes: [StudioLibraryNote], zoom: Zoom, citedMetadataNames: Set<String> = [],
         citedOnly: Bool = false, calendar: Calendar = .current) {
        var grouped: [Date: [Segment]] = [:]
        var citedTotal = 0
        for note in notes {
            let cited = note.metadataURL.map { citedMetadataNames.contains($0.lastPathComponent) } ?? false
            if cited { citedTotal += 1 }
            if citedOnly && !cited { continue }
            guard let start = calendar.dateInterval(of: zoom.component, for: note.absoluteDate)?.start else { continue }
            let kind = note.kind
            grouped[start, default: []].append(Segment(
                note: note, kind: kind, minutes: note.minutes, isCited: cited))
        }
        buckets = grouped.map { start, segments in
            // Time order: left to right is morning to evening, so a pointer moving
            // along the bar walks through the day.
            let ordered = segments.sorted { $0.note.absoluteDate < $1.note.absoluteDate }
            var groups: [Group] = []
            for isCited in [true, false] {
                for kind in Kind.allCases {
                    let items = ordered.filter { $0.isCited == isCited && $0.kind == kind }
                    if !items.isEmpty { groups.append(Group(kind: kind, isCited: isCited, segments: items)) }
                }
            }
            let section = zoom.sectionComponent.flatMap { calendar.dateInterval(of: $0, for: start)?.start }
            return Bucket(start: start, section: section, segments: ordered, groups: groups)
        }.sorted { $0.start > $1.start }
        longestBucketMinutes = buckets.map(\.minutes).max() ?? 0
        longestBucketCount = buckets.map(\.segments.count).max() ?? 0
        totalCount = notes.count
        citedCount = citedTotal
    }

    /// A row's bar length: how many notes the period has, on a square-root
    /// scale so a day of three notes is still visible next to a day of 170, and
    /// a busy day never looks emptier than a quiet one.
    static func barWidth(count: Int, longest: Int, available: Double) -> Double {
        guard count > 0, longest > 0, available > 0 else { return 0 }
        return available * (Double(min(count, longest)) / Double(longest)).squareRoot()
    }

    /// The note under the pointer: the bar is split into equal slots, one per
    /// note, and any point of a slot (or a little past the bar's end) picks it,
    /// however thin the slot is drawn.
    static func noteIndex(at x: Double, count: Int, barWidth: Double, slop: Double = 8) -> Int? {
        guard count > 0, barWidth > 0, x >= 0, x <= barWidth + slop else { return nil }
        return min(count - 1, Int(x / (barWidth / Double(count))))
    }

    /// «38 мин», «1 ч 10», «312 ч»: the bucket's time to read and listen.
    static func durationLabel(_ minutes: Double) -> String {
        let total = Int(minutes.rounded())
        if total < 1 { return "< 1 мин" }
        if total < 60 { return "\(total) мин" }
        let hours = total / 60, rest = total % 60
        return hours >= 10 || rest == 0 ? "\(hours) ч" : "\(hours) ч \(rest)"
    }

    static func minutes(of note: Note, kind: Kind? = nil) -> Double {
        let resolvedKind = kind ?? Kind.classify(note)
        if note.duration > 0 {
            return max(minimumMinutes, note.duration / 60.0)
        }
        let body = (note.refinedText ?? note.text).trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedKind == .image && body.isEmpty {
            return textlessImageMinutes
        }
        return max(minimumMinutes, Double(body.count) / charactersPerMinute)
    }

    static func citedMetadataNames(in document: PersonalDocument) -> Set<String> {
        Set(document.blocks.flatMap { document.sources(in: $0) }
            .map { ($0.target as NSString).lastPathComponent }
            .filter { $0.hasSuffix(".meta.json") })
    }

    static func citingBlock(for note: StudioLibraryNote, in document: PersonalDocument) -> PersonalDocument.Block? {
        guard let name = note.metadataURL?.lastPathComponent else { return nil }
        return document.blocks.first { block in
            document.sources(in: block).contains { ($0.target as NSString).lastPathComponent == name }
        }
    }
}
