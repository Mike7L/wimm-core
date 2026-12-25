import Foundation
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif

// The operations of `Rust/crates/wimm-core/src/studio.rs` that `CloudRecordingSyncService` uses. Log lines name
// records and counts, never a note.

struct Empty: Decodable {}

public enum SyncError: LocalizedError {
    case noRecord
    /// Another device saves the same note again and again.
    case keepsChanging
    /// Why the core did not do it. The next note may still go through.
    case refused(String)
    /// A record does not hold what it must.
    case invalidRecord(String)

    public var errorDescription: String? {
        switch self {
        case .noRecord: "the record is gone from iCloud"
        case .keepsChanging: "changed in iCloud"
        case .refused(let reason), .invalidRecord(let reason): reason
        }
    }
}

private struct SyncAnswer<Answer: Decodable>: Decodable {
    let result: Result<Answer, SyncError>
    private enum CodingKeys: CodingKey { case refused }

    init(from decoder: Decoder) throws {
        if let reason = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .refused) {
            result = .failure(.refused(reason))
        } else {
            result = .success(try Answer(from: decoder))
        }
    }
}

extension RustCore {
    /// A `NoteReadError` says that the ledger or the core cannot be used, a `SyncError` that this one step failed.
    func sync<Answer: Decodable>(_ request: some RustCoreRequest) throws -> Answer {
        let said: SyncAnswer<Answer> = try call(request)
        return try said.result.get()
    }
}

/// What CloudKit answered instead of what it was asked for.
struct SyncCloudError: Encodable {
    let code: Int?
    let retry_after: Double?
    let text: String

    init(_ error: Error) {
        #if canImport(CloudKit)
        let cloud = error as? CKError
        code = cloud?.code.rawValue
        retry_after = cloud?.retryAfterSeconds
        #else
        code = nil
        retry_after = nil
        #endif
        text = "\(error)"
    }
}

/// This device's name in iCloud's records.
public struct SyncDevice: RustCoreRequest {
    public let op = "sync_device"
    private struct Answer: Decodable { let id: String }

    public static func id(_ core: RustCore) throws -> String {
        try (core.sync(SyncDevice()) as Answer).id
    }
}

struct SyncDone: Decodable {
    let log: [String]
}

struct SyncFailure: Decodable {
    /// The next request would fail too.
    let stops: Bool
    let awaits_network: Bool
    let log: [String]
}

struct SyncAdd: RustCoreRequest {
    let op = "sync_add"
    let file: String
}

struct SyncQueue: RustCoreRequest {
    let op = "sync_queue"
    let untracked: Bool
    let edits: Bool
    let capturing: [String]
}

struct SyncWindow: RustCoreRequest {
    let op = "sync_window"
    let full: Bool
    let recent: Bool

    struct Answer: Decodable {
        /// Milliseconds; nil lists every record.
        let since: Int64?
        let started: Int64
    }
}

struct SyncWindowDone: RustCoreRequest {
    let op = "sync_window_done"
    let started: Int64
}

struct SyncUnseen: RustCoreRequest {
    let op = "sync_unseen"
    let summaries: [SyncSummary]

    struct Answer: Decodable {
        let notes: [SyncSummary]
        let log: [String]?
    }
}

struct SyncReceive: RustCoreRequest {
    let op = "sync_receive"
    let summary: SyncSummary
}

struct SyncFiles: RustCoreRequest {
    let op = "sync_files"
    let summary: SyncSummary
    let head: SyncHead
}

struct SyncArrived: RustCoreRequest {
    let op = "sync_arrived"
    let receipt: String
    let assets: [SyncAsset]
    let tag: String?
}

/// Either `done`, or what to fetch for the next answer.
struct SyncReceived: Decodable {
    struct Done: Decodable {
        let changed: Bool
        let file: String?
    }
    let done: Done?
    let fetch_head: Bool?
    let deleted: Bool?
    let fetch: [Int]?
    let receipt: String?
    let log: [String]?
}

struct SyncDownloadFailed: RustCoreRequest {
    let op = "sync_download_failed"
    let id: String?
    let error: SyncCloudError
}

struct SyncOutbox: RustCoreRequest {
    let op = "sync_outbox"

    struct Answer: Decodable {
        /// Seconds that CloudKit still asks to wait.
        let wait: Double?
        let deletes: [String]
        let notes: [String]
        let log: [String]
    }
}

struct SyncReady: RustCoreRequest {
    let op = "sync_ready"
    let id: String
    let capturing: [String]

    struct Answer: Decodable {
        let is_ready: Bool
        let log: [String]
    }
}

struct SyncNextUpload: RustCoreRequest {
    let op = "sync_plan"
    let id: String
    let head: SyncHead?
}

struct SyncNextDelete: RustCoreRequest {
    let op = "sync_delete_plan"
    let id: String
    let head: SyncHead?
}

/// `save`, or a version to take in first, or nothing to do.
struct SyncNext: Decodable {
    let save: SyncPlan?
    let changed: SyncSummary?
    let log: [String]?
}

struct SyncSent: RustCoreRequest {
    let op = "sync_sent"
    let receipt: String
    let tag: String?
}

struct SyncDeleteSent: RustCoreRequest {
    let op = "sync_delete_sent"
    let receipt: String
}

struct SyncUploadFailed: RustCoreRequest {
    enum Step: String, Encodable { case note, delete }
    let op = "sync_failed"
    let id: String
    let step: Step
    let error: SyncCloudError
}

struct SyncStates: RustCoreRequest {
    let op = "sync_states"
    let unless: UInt64?

    struct Answer: Decodable {
        let revision: UInt64?
        /// By file name: `inCloud`, `waiting` or `failed`.
        let states: [String: String]?
        let errors: [String: String]?
        /// Of entries that name a preview picture of a note: that note's base.
        let bases: [String]?
    }
}

struct SyncCheck: RustCoreRequest {
    let op = "sync_check"
}
