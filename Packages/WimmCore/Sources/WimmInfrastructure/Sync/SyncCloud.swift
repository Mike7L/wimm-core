import Foundation
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif

/// What the sync engine asks of iCloud. What is saved, over which version and which files come down
/// is decided by the Rust core (`Rust/crates/wimm-core/src/sync.rs`).
public protocol SyncCloud: Sendable {
    /// The record without its files; nil when iCloud has none.
    func head(of id: String) async throws -> SyncHead?
    /// Saves over exactly the version that `head` names, or as a new record. nil: another version is there.
    func save(_ plan: SyncPlan, as id: String, over head: SyncHead?) async throws -> SyncSaved?
    /// Which records changed after `since` (all for nil), without their files.
    func changes(since: Date?) async throws -> [SyncSummary]
    /// The files with these numbers, and the version that they came with: it can be a later one than the head's.
    func assets(_ indexes: [Int], of id: String) async throws -> SyncAssets
    /// Asks for a silent push whenever a record changes.
    func subscribe() async throws
}

public struct SyncSummary: Codable, Sendable, Equatable {
    public var id: String
    /// Milliseconds.
    public var updated_at: Int64
    public var is_deleted: Bool
    public var tag: String?

    public init(id: String, updatedAt: Date, isDeleted: Bool, tag: String?) {
        self.id = id
        updated_at = updatedAt.syncMillis
        is_deleted = isDeleted
        self.tag = tag
    }
}

public struct SyncHead: Encodable, @unchecked Sendable {
    public var summary: SyncSummary
    public var manifest: String?
    /// `assetNRelativePath` by N.
    public var assets: [String?]
    /// What `save` needs again: the fetched `CKRecord`.
    public var record: AnyObject?

    public init(summary: SyncSummary, manifest: String?, assets: [String?], record: AnyObject? = nil) {
        self.summary = summary
        self.manifest = manifest
        self.assets = assets
        self.record = record
    }

    private enum CodingKeys: CodingKey { case summary, manifest, assets }
}

/// The fields to set on the record, exactly these.
public struct SyncPlan: Decodable, Sendable {
    public struct Fields: Decodable, Sendable {
        public var texts: [String: String]
        public var numbers: [String: Int64]
        /// Milliseconds.
        public var times: [String: Int64]
    }
    public struct Asset: Decodable, Sendable {
        public var key: String
        public var path: String
    }
    public var fields: Fields
    public var assets: [Asset]
    var receipt: String
    var log: [String]
}

public struct SyncSaved: Sendable {
    public var tag: String?
    public init(tag: String?) { self.tag = tag }
}

public struct SyncAssets: Sendable {
    public var files: [SyncAsset]
    public var tag: String?
    public init(files: [SyncAsset], tag: String?) {
        self.files = files
        self.tag = tag
    }
}

/// A file that came down, where CloudKit put it.
public struct SyncAsset: Encodable, @unchecked Sendable {
    public var index: Int
    public var path: String
    public var role: String?
    public var name: String?
    public var relative: String?
    /// CloudKit may remove the file once nothing holds its asset.
    private var holder: AnyObject?

    private enum CodingKeys: CodingKey { case index, path, role, name, relative }

    public init(index: Int, path: String, role: String?, name: String?, relative: String?, holder: AnyObject? = nil) {
        self.index = index
        self.path = path
        self.role = role
        self.name = name
        self.relative = relative
        self.holder = holder
    }
}

extension Date {
    var syncMillis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded(.down)) }
}

#if canImport(CloudKit)
/// The private database of the app's container. Records live in the default zone.
public final class CloudKitSyncCloud: SyncCloud, @unchecked Sendable {
    private static let recordType = "RecordingBundle"
    private static let subscriptionID = "recording-bundle-changes"
    /// 50 assets × 4 fields and the rest stay under CloudKit's 256 fields of a record type.
    private static let maxAssets = 50
    private let database: CKDatabase

    public init(containerIdentifier: String = "iCloud.com.micha.wimm") {
        database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
    }

    public func head(of id: String) async throws -> SyncHead? {
        let keys = ["manifestJSON", "assetCount", "syncId", "updatedAt", "isDeleted"]
            + (0..<Self.maxAssets).map { "asset\($0)RelativePath" }
        do {
            return Self.head(try await fetch(id, keys))
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    static func head(_ record: CKRecord) -> SyncHead {
        let count = min(max(record["assetCount"] as? Int ?? 0, 0), maxAssets)
        return SyncHead(
            // A record without a time is older than any other.
            summary: summary(record) ?? SyncSummary(id: record.recordID.recordName, updatedAt: Date(timeIntervalSince1970: 0),
                                                    isDeleted: false, tag: record.recordChangeTag),
            manifest: record["manifestJSON"] as? String,
            assets: (0..<count).map { record["asset\($0)RelativePath"] as? String },
            record: record)
    }

    static func newRecord(_ name: String) -> CKRecord {
        CKRecord(recordType: recordType, recordID: CKRecord.ID(recordName: name))
    }

    /// A record fetched without all its fields saves only those that are set on it.
    static func fill(_ record: CKRecord, with plan: SyncPlan) {
        for (key, text) in plan.fields.texts { record[key] = text as CKRecordValue }
        for (key, number) in plan.fields.numbers { record[key] = NSNumber(value: number) }
        for (key, time) in plan.fields.times { record[key] = Date(timeIntervalSince1970: Double(time) / 1000) as NSDate }
        for asset in plan.assets { record[asset.key] = CKAsset(fileURL: URL(fileURLWithPath: asset.path)) }
    }

    public func save(_ plan: SyncPlan, as id: String, over head: SyncHead?) async throws -> SyncSaved? {
        let record = head?.record as? CKRecord
            ?? Self.newRecord(id)
        Self.fill(record, with: plan)
        do {
            return SyncSaved(tag: try await database.save(record).recordChangeTag)
        } catch let error as CKError where error.code == .serverRecordChanged {
            return nil
        }
    }

    public func changes(since: Date?) async throws -> [SyncSummary] {
        let query = CKQuery(recordType: Self.recordType,
                            predicate: NSPredicate(format: "updatedAt > %@", (since ?? .distantPast) as NSDate))
        let keys = ["syncId", "updatedAt", "isDeleted"]
        var found: [SyncSummary] = []
        var page = try await database.records(matching: query, inZoneWith: nil, desiredKeys: keys,
                                              resultsLimit: CKQueryOperation.maximumResults)
        while true {
            let next = page.queryCursor
            // A full scan lists every record: a page's records go before the next page comes.
            try autoreleasepool {
                for (_, result) in page.matchResults {
                    if let summary = Self.summary(try result.get()) { found.append(summary) }
                }
            }
            page = ([], nil)
            guard let next else { return found }
            page = try await database.records(continuingMatchFrom: next, desiredKeys: keys,
                                              resultsLimit: CKQueryOperation.maximumResults)
        }
    }

    static func summary(_ record: CKRecord) -> SyncSummary? {
        guard let updatedAt = record["updatedAt"] as? Date else { return nil }
        return SyncSummary(id: record["syncId"] as? String ?? record.recordID.recordName, updatedAt: updatedAt,
                           isDeleted: (record["isDeleted"] as? Int ?? 0) != 0, tag: record.recordChangeTag)
    }

    public func assets(_ indexes: [Int], of id: String) async throws -> SyncAssets {
        // `syncId`: a record that is asked for no field at all would come with every one of them.
        let record = try await fetch(id, ["syncId"] + indexes.flatMap {
            ["asset\($0)", "asset\($0)Role", "asset\($0)Name", "asset\($0)RelativePath"]
        })
        let files = indexes.compactMap { index -> SyncAsset? in
            guard let asset = record["asset\(index)"] as? CKAsset, let file = asset.fileURL else { return nil }
            return SyncAsset(index: index, path: file.path, role: record["asset\(index)Role"] as? String,
                             name: record["asset\(index)Name"] as? String,
                             relative: record["asset\(index)RelativePath"] as? String, holder: asset)
        }
        return SyncAssets(files: files, tag: record.recordChangeTag)
    }

    public func subscribe() async throws {
        do {
            _ = try await database.subscription(for: Self.subscriptionID)
            return
        } catch let error as CKError where error.code == .unknownItem {}
        // The default zone has query subscriptions only.
        let subscription = CKQuerySubscription(
            recordType: Self.recordType, predicate: NSPredicate(value: true), subscriptionID: Self.subscriptionID,
            options: [.firesOnRecordCreation, .firesOnRecordUpdate, .firesOnRecordDeletion])
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        _ = try await database.save(subscription)
        log("[CloudSync] push subscription registered")
    }

    private func fetch(_ id: String, _ keys: [CKRecord.FieldKey]) async throws -> CKRecord {
        let record = CKRecord.ID(recordName: id)
        guard let result = try await database.records(for: [record], desiredKeys: keys)[record] else {
            throw CKError(.unknownItem)
        }
        return try result.get()
    }
}
#endif
