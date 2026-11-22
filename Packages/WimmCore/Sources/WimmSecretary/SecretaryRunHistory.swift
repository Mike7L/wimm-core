import Foundation
import WimmDomain

/// A format-2 packet pass in the owner's terms: what it wrote, what it left out and what it asks.
/// Built only from the run's own files (the edit report, the queue copy taken before the pass,
/// the run record); none of it is the model's retelling.
public struct SecretaryPassDigest: Sendable, Equatable {
    public struct Source: Sendable, Equatable, Hashable, Identifiable {
        /// `S…`
        public let id: String
        /// The note's file, as the packet named it.
        public let file: String
        public let reason: String?

        public init(id: String, file: String, reason: String?) { self.id = id; self.file = file; self.reason = reason }
    }

    /// False when the whole reply was refused: nothing was written.
    public let accepted: Bool
    /// Notes the packet held, partial previews included.
    public let sourceCount: Int
    /// Accepted edits that replaced or removed existing text, plus rewritten status lines.
    public let changed: Int
    /// Accepted edits that only added text.
    public let added: Int
    public let used: [Source]
    /// Decided with nothing written: `reviewed`, and previews judged not a note.
    public let leftOut: [Source]
    public let unfinished: [Source]
    /// Still in the queue after the pass: unmentioned, or dropped with a refused edit.
    public let returned: [Source]
    /// `Q…` numbers this pass added to the review queue.
    public let questions: [Int]
    /// Capture dates of the oldest and the newest note in the packet.
    public let noteDates: ClosedRange<Date>?

    public init(accepted: Bool, sourceCount: Int, changed: Int, added: Int, used: [Source], leftOut: [Source],
                unfinished: [Source], returned: [Source], questions: [Int], noteDates: ClosedRange<Date>?) {
        self.accepted = accepted; self.sourceCount = sourceCount; self.changed = changed; self.added = added
        self.used = used; self.leftOut = leftOut; self.unfinished = unfinished; self.returned = returned
        self.questions = questions; self.noteDates = noteDates
    }
}

/// One finished or interrupted run as the secretary window shows it: the run record plus, for a
/// response-format-2 packet pass, what the host made of the reply (`packet-edit-report.json`).
/// Read-only; nothing here writes into a run.
public struct SecretaryRunSummary: Sendable, Identifiable, Equatable {
    public struct Edits: Sendable, Equatable {
        public struct Entry: Sendable, Equatable, Hashable {
            public let source: String
            public let detail: String?
        }
        public let accepted: Bool
        public let rejection: String?
        public let lazyReply: Bool
        public let editCount: Int
        /// used | reviewed | unfinished | unmentioned | rejected → number of sources.
        public let outcomes: [String: Int]
        public let unfinished: [Entry]
        /// Text the accepted edits removed, verbatim, for review.
        public let deleted: [Entry]
        public func count(_ outcome: String) -> Int { outcomes[outcome] ?? 0 }
    }

    public let id: String
    public let directory: URL
    public let record: SecretaryRunRecord?
    public let edits: Edits?
    /// The same pass in the owner's terms; nil for a run without a format-2 report.
    public let digest: SecretaryPassDigest?

    public init(id: String, directory: URL, record: SecretaryRunRecord?, edits: Edits?, digest: SecretaryPassDigest?) {
        self.id = id; self.directory = directory; self.record = record; self.edits = edits; self.digest = digest
    }

    /// Run ids start with `yyyyMMdd-HHmmss`; anything else in `secretary/runs` is not a run.
    public var startedAt: Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.date(from: String(id.prefix(15)))
    }
}

public enum SecretaryRunHistory {
    /// Newest runs first. Folders without `run.json` (experiments, prepared file sessions) are skipped.
    public static func recent(_ workspace: SecretaryWorkspace, limit: Int = 20) -> [SecretaryRunSummary] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: workspace.runsDirectory.path)) ?? []
        var runs: [SecretaryRunSummary] = []
        for name in names.sorted(by: >) where name.first?.isNumber == true {
            let directory = workspace.runDirectory(name)
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("run.json").path) else { continue }
            runs.append(load(directory))
            if runs.count == limit { break }
        }
        return runs
    }

    public static func load(_ directory: URL) -> SecretaryRunSummary {
        let record = SecretaryDispatcher.readRecord(directory)
        let report = (try? Data(contentsOf: directory.appendingPathComponent(SecretaryPacket.editsReportName)))
            .flatMap { try? JSONDecoder().decode(SecretaryPacket.EditsReport.self, from: $0) }
        return SecretaryRunSummary(id: directory.lastPathComponent, directory: directory, record: record,
                                   edits: report.map(edits),
                                   digest: report.map { digest($0, record: record, directory: directory) })
    }

    static func digest(_ report: SecretaryPacket.EditsReport, record: SecretaryRunRecord?, directory: URL) -> SecretaryPassDigest {
        func sources(_ outcomes: Set<String>) -> [SecretaryPassDigest.Source] {
            report.sources.filter { outcomes.contains($0.outcome) }.map { .init(id: $0.id, file: $0.file, reason: $0.reason) }
        }
        let notNotes = (report.previews ?? []).filter { $0.outcome == "not_a_note" }
            .map { SecretaryPassDigest.Source(id: $0.id, file: $0.file, reason: $0.reason) }
        let edits = report.accepted ? report.edits : []
        let replaced = edits.filter { !($0.deleted ?? "").isEmpty }.count
        let statusLines = report.accepted ? (report.statusUpdates ?? []).filter(\.accepted).count : 0
        // The queue gets the reply's questions only when the reply was applied.
        let asked = report.accepted ? record?.result?.questions?.count ?? 0 : 0
        var numbers: [Int] = []
        if asked > 0, let before = try? String(contentsOf: directory.appendingPathComponent(SecretaryPacket.queueBeforeName), encoding: .utf8) {
            let last = SecretaryReviewQueue.lastNumber(in: before)
            numbers = Array(last + 1...last + asked)
        }
        let dates = (report.sources.map(\.file) + (report.previews ?? []).map(\.file))
            .compactMap { FileStore.recordingDateFromFileName(URL(fileURLWithPath: $0)) }
        return SecretaryPassDigest(
            accepted: report.accepted, sourceCount: report.sources.count + (report.previews ?? []).count,
            changed: replaced + statusLines, added: edits.count - replaced,
            used: sources(["used"]), leftOut: sources(["reviewed"]) + notNotes, unfinished: sources(["unfinished"]),
            returned: sources(["unmentioned", "rejected"]), questions: numbers,
            noteDates: dates.min().flatMap { first in dates.max().map { first...$0 } })
    }

    static func edits(_ report: SecretaryPacket.EditsReport) -> SecretaryRunSummary.Edits {
        let outcomes = Dictionary(grouping: report.sources, by: \.outcome).mapValues(\.count)
        return .init(accepted: report.accepted, rejection: report.rejection, lazyReply: report.lazyReply,
                     editCount: report.edits.count, outcomes: outcomes,
                     unfinished: report.sources.filter { $0.outcome == "unfinished" }.map { .init(source: $0.id, detail: $0.reason) },
                     deleted: report.edits.compactMap { edit in
                         guard let deleted = edit.deleted, !deleted.isEmpty else { return nil }
                         return .init(source: edit.sources.joined(separator: ", "), detail: deleted)
                     })
    }
}

/// Which reply shape packet passes ask for. Format 2 is the only supported format (Format 1 has been removed).
public enum SecretaryResponseFormatSetting {
    public static func current(_ workspace: SecretaryWorkspace) -> Int { 2 }

    /// Format 2 is available when its protocol exists in one of the two places.
    public static func isAvailable(_ workspace: SecretaryWorkspace) -> Bool {
        FileManager.default.fileExists(atPath: policy(workspace).path) || FileManager.default.fileExists(atPath: parked(workspace).path)
    }

    public static func set(_ format: Int, in workspace: SecretaryWorkspace) throws {
        guard format == 2 else {
            throw SecretaryPacket.Failure("Only response format 2 is supported; format 1 has been removed.")
        }
        let from = parked(workspace), to = policy(workspace)
        guard FileManager.default.fileExists(atPath: from.path) else { return }
        if FileManager.default.fileExists(atPath: to.path) { try FileManager.default.removeItem(at: to) }
        try FileManager.default.moveItem(at: from, to: to)
    }

    static func policy(_ workspace: SecretaryWorkspace) -> URL { workspace.root.appendingPathComponent(SecretaryPacket.editsPolicyPath) }
    static func parked(_ workspace: SecretaryWorkspace) -> URL { workspace.root.appendingPathComponent(SecretaryPacket.editsPolicyPath + ".off") }
}

/// Reasoning effort for runs started from the app. Empty means automatic: the agent's own
/// default, except format-2 packet passes on Haiku, which run at high (`packetEffort`).
public enum SecretaryEffortSetting {
    public static let defaultsKey = "Secretary.effort"
    public static let options = ["", "low", "medium", "high"]

    public static func preferred(defaults: UserDefaults = .standard) -> String {
        let value = defaults.string(forKey: defaultsKey) ?? ""
        return options.contains(value) ? value : ""
    }

    public static func store(_ value: String, defaults: UserDefaults = .standard) {
        if value.isEmpty || !options.contains(value) { defaults.removeObject(forKey: defaultsKey) }
        else { defaults.set(value, forKey: defaultsKey) }
    }
}
