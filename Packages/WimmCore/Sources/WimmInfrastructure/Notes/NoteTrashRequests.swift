import Foundation
import WimmDomain

/// Trash requests from an agent (`wimm notes trash --apply`, the Rust CLI, on
/// the Mac or carried here from a mirror): the user asked to move these notes
/// to Trash. The CLI never moves a library file; Studio, the one writer of the
/// sync ledger and the only process that reaches iCloud, carries the request
/// out with its own delete (`NoteTrash`) and answers with a receipt.
///
/// The contract is the Rust module `wimm_core::trash`: one request is one file
/// in `<library>/Requests/trash`, and its state is its extension. Every change
/// of state is an atomic rename of `<id>.request`, so a cancel (`.cancelled`)
/// and this claim (`.claimed`) can never both win. `<id>.receipt.json` holds
/// the answer, one entry per name.
public enum NoteTrashRequests {
    /// Darwin notify name the CLI posts after it queued a request.
    public static let wakeName = "com.micha.wimm.studio.trashRequests"
    static let maxNotes = 25
    /// Receipts and cancelled requests are kept this long, then removed.
    static let keepSeconds: TimeInterval = 30 * 24 * 3600

    public static func queueDirectory() -> URL {
        StoragePaths.baseDirectory()
            .appendingPathComponent("Requests", isDirectory: true)
            .appendingPathComponent("trash", isDirectory: true)
    }

    struct Request: Decodable {
        let version: Int
        let id: String
        let createdAt: String
        let expiresAt: String
        let names: [String]
        let origin: String
    }

    public struct NoteResult: Codable, Equatable, Sendable {
        public let name: String
        /// `trashed` or `refused`.
        public let result: String
        /// For a trashed note: `sent`, `queued`, `local` or `failed` (`NoteTrash.CloudOutcome`).
        public let cloud: String?
        public let reason: String?
    }

    public struct Receipt: Codable, Equatable, Sendable {
        public let version: Int
        public let id: String
        public let finishedAt: String
        /// `done`, `expired` or `invalid`.
        public let status: String
        public let notes: [NoteResult]
    }

    /// The user's delete of one note, as Studio does it from its own list.
    public typealias TrashOne = @Sendable (URL) async -> (trashed: URL?, cloud: NoteTrash.CloudOutcome?)

    /// Carries out every waiting request once and returns their receipts.
    /// Callers run it one at a time (Studio: `StudioTrashRequests`).
    public static func runPending(
        directory: URL = queueDirectory(),
        now: Date = Date(),
        isRecording: @Sendable (URL) -> Bool = { CaptureInProgress.contains($0) },
        trash: TrashOne
    ) async -> [Receipt] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        removeOld(entries, now: now)
        var receipts: [Receipt] = []
        // A `.claimed` without a receipt was interrupted (Studio quit or crashed):
        // run it again; notes it already moved are reported as not found.
        let claimedLeft = entries.filter { $0.pathExtension == "claimed" }
            .filter { !fm.fileExists(atPath: receiptURL(directory, id($0)).path) }
        for claimed in claimedLeft.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            receipts.append(await carryOut(claimed, directory: directory, now: now, isRecording: isRecording, trash: trash))
        }
        let waiting = entries.filter { $0.pathExtension == "request" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for request in waiting {
            let id = id(request)
            if fm.fileExists(atPath: directory.appendingPathComponent("\(id).cancelled").path) {
                try? fm.removeItem(at: request)
                continue
            }
            let claimed = directory.appendingPathComponent("\(id).claimed")
            // The claim: the same rename a cancel makes, so only one of them succeeds.
            do {
                try fm.moveItem(at: request, to: claimed)
            } catch {
                continue
            }
            receipts.append(await carryOut(claimed, directory: directory, now: now, isRecording: isRecording, trash: trash))
        }
        return receipts
    }

    private static func id(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }

    private static func receiptURL(_ directory: URL, _ id: String) -> URL {
        directory.appendingPathComponent("\(id).receipt.json")
    }

    private static func carryOut(
        _ claimed: URL, directory: URL, now: Date,
        isRecording: @Sendable (URL) -> Bool, trash: TrashOne
    ) async -> Receipt {
        let fileID = id(claimed)
        let receipt: Receipt
        if let request = decode(claimed, fileID: fileID) {
            receipt = await perform(request, now: now, isRecording: isRecording, trash: trash)
        } else {
            receipt = Receipt(version: 1, id: fileID, finishedAt: stamp(now), status: "invalid", notes: [])
        }
        write(receipt, to: receiptURL(directory, fileID))
        try? FileManager.default.removeItem(at: claimed)
        log("[TrashRequest] \(receipt.id) \(receipt.status): "
            + "trashed=\(receipt.notes.filter { $0.result == "trashed" }.count) "
            + "refused=\(receipt.notes.filter { $0.result == "refused" }.count)")
        return receipt
    }

    private static func decode(_ url: URL, fileID: String) -> Request? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) < 1_000_000,
              let data = try? Data(contentsOf: url),
              let request = try? JSONDecoder().decode(Request.self, from: data),
              request.version == 1,
              let uuid = UUID(uuidString: request.id),
              uuid.uuidString.lowercased() == request.id, request.id == fileID,
              (1...maxNotes).contains(request.names.count),
              ["mac", "mirror"].contains(request.origin),
              date(request.createdAt) != nil, date(request.expiresAt) != nil
        else { return nil }
        return request
    }

    private static func perform(
        _ request: Request, now: Date, isRecording: @Sendable (URL) -> Bool, trash: TrashOne
    ) async -> Receipt {
        guard let expires = date(request.expiresAt), now <= expires else {
            let notes = request.names.map {
                NoteResult(name: $0, result: "refused", cloud: nil, reason: "request expired")
            }
            return Receipt(version: 1, id: request.id, finishedAt: stamp(now), status: "expired", notes: notes)
        }
        // The same checks as every listed delete: plain names of notes in Recordings.
        let plan = NoteTrashBatch.plan(names: request.names)
        var byName: [String: NoteResult] = [:]
        for (name, reason) in plan.rejected {
            byName[name] = NoteResult(name: name, result: "refused", cloud: nil, reason: reason.rawValue)
        }
        for url in plan.notes {
            let name = url.lastPathComponent
            if isRecording(url) {
                byName[name] = NoteResult(name: name, result: "refused", cloud: nil, reason: "being recorded")
                continue
            }
            let outcome = await trash(url)
            byName[name] = outcome.trashed == nil
                ? NoteResult(name: name, result: "refused", cloud: nil, reason: "could not be moved to Trash")
                : NoteResult(name: name, result: "trashed", cloud: outcome.cloud?.rawValue, reason: nil)
        }
        let notes = request.names.compactMap { raw -> NoteResult? in
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return byName[name]
        }
        return Receipt(version: 1, id: request.id, finishedAt: stamp(now), status: "done", notes: notes)
    }

    private static func write(_ receipt: Receipt, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(receipt).write(to: url, options: .atomic)
        } catch {
            log("[TrashRequest] could not write receipt \(url.lastPathComponent): \(error)")
        }
    }

    private static func removeOld(_ entries: [URL], now: Date) {
        let fm = FileManager.default
        for url in entries where url.lastPathComponent.hasSuffix(".receipt.json") || url.pathExtension == "cancelled" {
            guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > keepSeconds else { continue }
            try? fm.removeItem(at: url)
        }
    }

    private static func date(_ raw: String) -> Date? {
        ISO8601DateFormatter().date(from: raw)
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter.string(from: date)
    }
}
