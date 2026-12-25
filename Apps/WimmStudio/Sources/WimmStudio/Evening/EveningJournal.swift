import Foundation
import WimmDomain

/// The evening journal as its window holds it, and what the window asks of the Rust core (`evening.rs`), which knows
/// the evenings, their questions, the digest and the note on disk. Design: `docs/Evening_Journal_Design.md`.
enum EveningJournal {
    /// An evening lasts until 4 AM: a note at 00:40 belongs to the day before.
    static let dayStartHour = 4
    static let digestHeading = "День"
    static let thoughtsHeading = "Мысли"

    struct Section: Codable, Equatable, Sendable {
        /// Empty for the text before the first heading.
        var heading: String
        var body: String
    }

    /// The note as `# title` plus `## heading` sections.
    struct Document: Codable, Equatable, Sendable {
        var title: String
        var sections: [Section]

        func body(of heading: String) -> String? {
            sections.first { $0.heading == heading }?.body
        }

        /// Sets a section's body. A new question goes before "Мысли", which stays last.
        mutating func setBody(_ body: String, of heading: String) {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = sections.firstIndex(where: { $0.heading == heading }) {
                sections[index].body = trimmed
                return
            }
            let place: Int? = switch heading {
            case EveningJournal.thoughtsHeading: nil
            case EveningJournal.digestHeading: sections.firstIndex { !$0.heading.isEmpty }
            default: sections.firstIndex { $0.heading == EveningJournal.thoughtsHeading }
            }
            sections.insert(Section(heading: heading, body: trimmed), at: place ?? sections.count)
        }
    }

    /// What the digest needs to know about one library note.
    struct DayNote: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case voice, text, image, pdf }
        private let milliseconds: Int64
        let title: String
        let kind: Kind
        /// File name of the note's sidecar, the link target in the digest.
        let metadataName: String
        let minutes: Double

        var date: Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

        init(date: Date, title: String, kind: Kind, metadataName: String, minutes: Double) {
            milliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded())
            self.title = title
            self.kind = kind
            self.metadataName = metadataName
            self.minutes = minutes
        }

        private enum CodingKeys: String, CodingKey {
            case milliseconds = "date", title, kind, metadataName = "sidecar", minutes
        }
    }

    /// The sidecars that a digest line links to.
    static func linkedMetadataNames(in line: String) -> Set<String> {
        Set(line.matches(of: #/\]\(([^)]+)\)/#).map { ($0.1.removingPercentEncoding ?? String($0.1)) as NSString }
            .map(\.lastPathComponent))
    }

    // MARK: - Requests

    /// Without a `day`: the evening that it is now.
    struct Open: RustCoreRequest, Sendable {
        let op = "evening_open"
        var day: String?

        struct Answer: Decodable, Sendable {
            let day: String
            let since: Date
            let until: Date
            /// Nil: the evening has no note yet.
            let file: String?
            let body: String
            let document: Document
            let digest: String?
            let prompts: [String]
            let closed_at: Date?
            let answers: [Spoken]
        }
    }

    /// A spoken answer: the file of its own audio note.
    struct Spoken: Decodable, Sendable {
        let file: String
        let prompt: String
    }

    struct Digest: RustCoreRequest {
        enum How: String, Encodable { case follow, add_missing, rebuild }
        let op = "evening_digest"
        let day: String
        let file: String?
        let document: Document
        let digest: String?
        let notes: [DayNote]
        let how: How

        struct Answer: Decodable {
            let document: Document
            let digest: String?
            let notes: [DayNote]
            let missing: [String]
            let is_to_save: Bool
        }
    }

    struct Save: RustCoreRequest, Sendable {
        let op = "evening_save"
        let day: String
        let file: String?
        let body: String
        let document: Document
        let digest: String?

        struct Answer: Decodable, Sendable {
            let file: String
            let body: String
            let is_new: Bool
            let is_written: Bool
            /// The evening had a note this window did not know of: the texts were joined, and `opened` is the note now.
            let is_merged: Bool
            let opened: Open.Answer?
            let is_digest_saved: Bool
        }
    }

    struct Attach: RustCoreRequest {
        let op = "evening_answer"
        let day: String
        let file: String
        let text: String
        let prompt: String
        let document: Document

        struct Answer: Decodable {
            let document: Document
            let answers: [Spoken]
            let is_signed: Bool
        }
    }

    struct Close: RustCoreRequest, Sendable {
        let op = "evening_close"
        let file: String

        struct Answer: Decodable, Sendable { let closed_at: Date }
    }
}
