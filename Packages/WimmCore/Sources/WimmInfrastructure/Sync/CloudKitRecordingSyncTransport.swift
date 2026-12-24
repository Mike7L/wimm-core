import Foundation
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif
#if os(macOS) && canImport(Security)
import Security
#endif

// The CloudKit implementation of CloudRecordingSyncTransport.

#if canImport(CloudKit)
public final class CloudKitRecordingSyncTransport: CloudRecordingSyncTransport, @unchecked Sendable {
    private let database: CKDatabase

    public init(containerIdentifier: String = "iCloud.com.micha.wimm") {
        self.database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
    }

    public func upload(bundle: LocalRecordingBundle) async throws -> String? {
        try await uploadReporting(bundle: bundle).changeTag
    }

    public func uploadReporting(bundle: LocalRecordingBundle) async throws -> RecordingUploadResult {
        // An extension's new note: a record already there is unseen.
        try await uploadReporting(bundle: bundle, replacing: nil)
    }

    public func uploadReporting(bundle: LocalRecordingBundle, replacing seen: RecordingSyncEntry?) async throws -> RecordingUploadResult {
        let recordID = CKRecord.ID(recordName: bundle.manifest.syncId.rawValue)
        // Fetch only the bookkeeping fields: a full fetch downloaded every
        // asset of the record just to overwrite it. A partially fetched record
        // saves only the fields set below; the rest stay as they are.
        let existing: CKRecord?
        do {
            existing = try await fetch(recordID, desiredKeys: Self.bookkeepingKeys)
        } catch let error as CKError where error.code == .unknownItem {
            existing = nil
        }
        if let existing, let cloud = Self.summary(of: existing), !cloud.isSeen(by: seen) {
            throw RecordingSyncError.changedInCloud(cloud)
        }
        do {
            return try await save(bundle, onto: existing, recordID: recordID)
        } catch let error as CKError where Self.isAlreadyInCloud(error) {
            // Another device saved between the fetch and the save.
            let current = try await fetch(recordID, desiredKeys: Self.bookkeepingKeys)
            guard let cloud = Self.summary(of: current) else { throw error }
            throw RecordingSyncError.changedInCloud(cloud)
        }
    }

    /// CKError.serverRecordChanged: "record to insert already exists", or a
    /// change tag older than the server's.
    static func isAlreadyInCloud(_ error: CKError) -> Bool {
        error.code == .serverRecordChanged
    }

    private func save(
        _ bundle: LocalRecordingBundle,
        onto existing: CKRecord?,
        recordID: CKRecord.ID
    ) async throws -> RecordingUploadResult {
        let record = existing ?? CKRecord(recordType: "RecordingBundle", recordID: recordID)
        let sent = try Self.fill(record, with: bundle, existing: existing)
        let saved = try await save(record)
        return RecordingUploadResult(
            changeTag: saved.recordChangeTag,
            sent: sent,
            skipped: bundle.files.count - sent.count,
            updatedAt: record["updatedAt"] as? Date
        )
    }

    /// Whole seconds, always later than the version it replaces, whatever this device's clock says.
    static func stamp(_ now: Date, over existing: Date?) -> Date {
        let previous = existing?.timeIntervalSince1970.rounded(.down) ?? -.infinity
        return Date(timeIntervalSince1970: max(now.timeIntervalSince1970.rounded(.down), previous + 1))
    }

    /// Writes the bundle into `record` and returns the files whose assets it
    /// set. `existing` is the cloud's copy (bookkeeping fields only) when
    /// there is one: its unchanged files are not sent again.
    static func fill(_ record: CKRecord, with bundle: LocalRecordingBundle, existing: CKRecord?) throws -> [RecordingBundleFile] {
        let previousFiles = existing.flatMap(Self.manifest(of:))?.files ?? []
        record["syncId"] = bundle.manifest.syncId.rawValue as CKRecordValue
        record["prefix"] = bundle.manifest.filenamePrefix as CKRecordValue
        record["createdAt"] = bundle.manifest.createdAt as NSDate
        // The upload time, not the manifest's file time: other devices scan
        // "updated since", and an old file uploaded today (a Voice Memos
        // import keeps its recording date) must count as new today. It is
        // also the version a newer copy is judged by.
        record["updatedAt"] = Self.stamp(Date(), over: existing?["updatedAt"] as? Date) as NSDate
        record["originDeviceId"] = bundle.manifest.originDeviceId as CKRecordValue
        record["schemaVersion"] = bundle.manifest.schemaVersion as CKRecordValue
        record["isDeleted"] = bundle.manifest.isDeleted as CKRecordValue

        let manifestData = try JSONEncoder.wimmSyncEncoder.encode(bundle.manifest)
        record["manifestJSON"] = String(decoding: manifestData, as: UTF8.self) as CKRecordValue

        // CloudKit caps a record type at 256 fields and each asset takes 4
        // (asset/Role/Name/RelativePath), so bundles with 60+ attachments made
        // the save fail permanently. Keep the most important roles and drop the
        // attachment tail; the full file list stays in manifestJSON.
        let files = Self.prioritizedFiles(bundle.files, limit: Self.maxAssetsPerRecord)
        record["assetCount"] = files.count as CKRecordValue
        record["assetTruncated"] = (files.count < bundle.files.count) as CKRecordValue
        if files.count < bundle.files.count {
            log("[CloudSync] \(bundle.manifest.filenamePrefix): uploading \(files.count)/\(bundle.files.count) files (CloudKit field limit)")
        }

        var sent: [RecordingBundleFile] = []
        for (index, file) in files.enumerated() {
            // Re-sending an unchanged audio file on every sidecar edit would
            // make each transcript or card update cost the whole recording.
            if let existing,
               existing["asset\(index)RelativePath"] as? String == file.descriptor.relativePath,
               Self.isUnchanged(file.descriptor, comparedTo: previousFiles) {
                continue
            }
            record["asset\(index)"] = CKAsset(fileURL: file.url)
            record["asset\(index)Role"] = file.descriptor.role.rawValue as CKRecordValue
            record["asset\(index)Name"] = file.descriptor.fileName as CKRecordValue
            record["asset\(index)RelativePath"] = file.descriptor.relativePath as CKRecordValue
            sent.append(file.descriptor)
        }
        return sent
    }

    static func isUnchanged(_ file: RecordingBundleFile, comparedTo previous: [RecordingBundleFile]) -> Bool {
        guard file.role != .metadata,
              let old = previous.first(where: { $0.relativePath == file.relativePath }) else {
            return false
        }
        return old.byteSize == file.byteSize
            && old.modifiedAt.timeIntervalSince1970.rounded(.down) == file.modifiedAt.timeIntervalSince1970.rounded(.down)
    }

    static let subscriptionID = "recording-bundle-changes"

    /// Records live in the default zone, where only query subscriptions work.
    public func ensureChangeSubscription() async throws {
        do {
            _ = try await database.subscription(for: Self.subscriptionID)
            return
        } catch let error as CKError where error.code == .unknownItem {
            // not registered yet
        }
        let subscription = CKQuerySubscription(
            recordType: "RecordingBundle",
            predicate: NSPredicate(value: true),
            subscriptionID: Self.subscriptionID,
            options: [.firesOnRecordCreation, .firesOnRecordUpdate, .firesOnRecordDeletion]
        )
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        _ = try await database.save(subscription)
        log("[CloudSync] push subscription registered")
    }

    static var bookkeepingKeys: [CKRecord.FieldKey] {
        ["manifestJSON", "assetCount", "syncId", "prefix", "updatedAt", "isDeleted"]
            + (0..<maxAssetsPerRecord).map { "asset\($0)RelativePath" }
    }

    static func manifest(of record: CKRecord) -> RecordingBundleManifest? {
        guard let json = record["manifestJSON"] as? String, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder.wimmSyncDecoder.decode(RecordingBundleManifest.self, from: data)
    }

    /// 50 assets × 4 fields plus the scalar fields stays safely under
    /// CloudKit's 256-fields-per-record-type limit.
    static let maxAssetsPerRecord = 50

    static func prioritizedFiles(_ files: [LocalRecordingBundleFile], limit: Int) -> [LocalRecordingBundleFile] {
        guard files.count > limit else { return files }
        let rank: [RecordingBundleFileRole: Int] = [
            .primary: 0, .metadata: 1, .mini: 2, .screenshot: 3, .attachment: 4, .other: 5,
        ]
        let sorted = files.enumerated().sorted { lhs, rhs in
            let lr = rank[lhs.element.descriptor.role] ?? 5
            let rr = rank[rhs.element.descriptor.role] ?? 5
            return lr != rr ? lr < rr : lhs.offset < rhs.offset
        }
        return sorted.prefix(limit).map(\.element)
    }

    /// Lists what the cloud holds without downloading any asset. `updatedAt`
    /// is the uploading device's file time, not the server's save time, so a
    /// lower bound only narrows the scan — callers must pick it with that
    /// slack in mind. Paged with a cursor: the one-shot `perform(_:)` returned
    /// only the first batch, and everything past it was silently skipped.
    public func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary] {
        let lowerBound = since ?? Date.distantPast
        let predicate = NSPredicate(format: "updatedAt > %@", lowerBound as NSDate)
        let query = CKQuery(recordType: "RecordingBundle", predicate: predicate)
        // A full scan lists every record (~10k): each page becomes summaries
        // as it arrives, so the CKRecords never pile up all at once.
        return try await performAllPages(
            query,
            desiredKeys: ["syncId", "updatedAt", "isDeleted", "prefix"],
            transform: Self.summary(of:)
        )
    }

    static func summary(of record: CKRecord) -> RemoteRecordingSummary? {
        guard let updatedAt = record["updatedAt"] as? Date else { return nil }
        let rawID = record["syncId"] as? String ?? record.recordID.recordName
        return RemoteRecordingSummary(
            syncId: SyncRecordingID(rawValue: rawID),
            updatedAt: updatedAt,
            isDeleted: (record["isDeleted"] as? Int ?? 0) != 0,
            filenamePrefix: record["prefix"] as? String ?? "",
            changeTag: record.recordChangeTag
        )
    }

    public func fetchBundle(
        syncId: SyncRecordingID,
        skipping: @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool
    ) async throws -> RemoteRecordingBundle {
        let recordID = CKRecord.ID(recordName: syncId.rawValue)
        // Look before downloading: a changed sidecar should not pull the whole
        // recording again when this device already holds the same audio.
        let head = try await fetch(recordID, desiredKeys: Self.bookkeepingKeys)
        guard (head["isDeleted"] as? Int ?? 0) == 0 else {
            throw RecordingSyncError.invalidCloudPayload("deleted meanwhile")
        }
        guard let manifest = Self.manifest(of: head) else {
            throw RecordingSyncError.invalidCloudPayload("missing manifestJSON")
        }
        let count = head["assetCount"] as? Int ?? 0
        var keys: [CKRecord.FieldKey] = ["manifestJSON", "assetCount"]
        for index in 0..<count {
            let path = head["asset\(index)RelativePath"] as? String
            if let path,
               let descriptor = manifest.files.first(where: { $0.relativePath == path }),
               skipping(manifest, descriptor) {
                continue
            }
            keys += ["asset\(index)", "asset\(index)Role", "asset\(index)Name", "asset\(index)RelativePath"]
        }
        // The head's tag: a save between the two fetches is then simply listed and merged again.
        return try decodeRemoteBundle(from: try await fetch(recordID, desiredKeys: keys), changeTag: head.recordChangeTag)
    }

    public func markDeleted(syncId: SyncRecordingID, updatedAt: Date) async throws {
        let recordID = CKRecord.ID(recordName: syncId.rawValue)
        let record = (try? await fetch(recordID, desiredKeys: Self.bookkeepingKeys)) ?? CKRecord(recordType: "RecordingBundle", recordID: recordID)
        // Saved after this delete was sent (restored meanwhile, or changed elsewhere): not over that.
        if let cloud = Self.summary(of: record), !cloud.isDeleted, cloud.updatedAt >= updatedAt {
            throw RecordingSyncError.changedInCloud(cloud)
        }
        record["syncId"] = syncId.rawValue as CKRecordValue
        record["updatedAt"] = Self.stamp(updatedAt, over: record["updatedAt"] as? Date) as NSDate
        record["isDeleted"] = true as CKRecordValue
        record["schemaVersion"] = 1 as CKRecordValue
        _ = try await save(record)
    }

    private func fetch(_ recordID: CKRecord.ID, desiredKeys: [CKRecord.FieldKey]) async throws -> CKRecord {
        let results = try await database.records(for: [recordID], desiredKeys: desiredKeys)
        guard let result = results[recordID] else {
            throw RecordingSyncError.invalidCloudPayload("fetch returned no record")
        }
        return try result.get()
    }

    private func fetch(_ recordID: CKRecord.ID) async throws -> CKRecord {
        try await withCheckedThrowingContinuation { continuation in
            database.fetch(withRecordID: recordID) { record, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let record {
                    continuation.resume(returning: record)
                } else {
                    continuation.resume(throwing: RecordingSyncError.invalidCloudPayload("fetch returned no record"))
                }
            }
        }
    }

    private func save(_ record: CKRecord) async throws -> CKRecord {
        try await withCheckedThrowingContinuation { continuation in
            database.save(record) { saved, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let saved {
                    continuation.resume(returning: saved)
                } else {
                    continuation.resume(throwing: RecordingSyncError.invalidCloudPayload("save returned no record"))
                }
            }
        }
    }

    /// Every page of the query, each record mapped by `transform` as its page
    /// arrives (nil drops it); only the mapped values are kept, in order.
    private func performAllPages<Value>(
        _ query: CKQuery,
        desiredKeys: [CKRecord.FieldKey],
        transform: (CKRecord) -> Value?
    ) async throws -> [Value] {
        var values: [Value] = []
        var page = try await database.records(
            matching: query,
            inZoneWith: nil,
            desiredKeys: desiredKeys,
            resultsLimit: CKQueryOperation.maximumResults
        )
        while true {
            let next = page.queryCursor
            try autoreleasepool {
                for (_, result) in page.matchResults {
                    let record = try result.get()
                    if let value = transform(record) { values.append(value) }
                }
            }
            // Drop this page's records before waiting for the next one.
            page = ([], nil)
            guard let cursor = next else { return values }
            page = try await database.records(
                continuingMatchFrom: cursor,
                desiredKeys: desiredKeys,
                resultsLimit: CKQueryOperation.maximumResults
            )
        }
    }

    private func decodeRemoteBundle(from record: CKRecord, changeTag: String?) throws -> RemoteRecordingBundle {
        guard let manifestJSON = record["manifestJSON"] as? String,
              let data = manifestJSON.data(using: .utf8) else {
            throw RecordingSyncError.invalidCloudPayload("missing manifestJSON")
        }
        let manifest = try JSONDecoder.wimmSyncDecoder.decode(RecordingBundleManifest.self, from: data)
        let count = record["assetCount"] as? Int ?? 0
        var files: [RemoteRecordingBundleFile] = []
        files.reserveCapacity(count)

        for index in 0..<count {
            guard let asset = record["asset\(index)"] as? CKAsset,
                  let fileURL = asset.fileURL else { continue }
            let fileData = try Data(contentsOf: fileURL)
            let descriptor = manifest.files.first {
                $0.relativePath == (record["asset\(index)RelativePath"] as? String)
            } ?? RecordingBundleFile(
                role: RecordingBundleFileRole(rawValue: record["asset\(index)Role"] as? String ?? "") ?? .other,
                relativePath: record["asset\(index)RelativePath"] as? String ?? "Recordings/\(record["asset\(index)Name"] as? String ?? UUID().uuidString)",
                fileName: record["asset\(index)Name"] as? String ?? UUID().uuidString,
                byteSize: UInt64(fileData.count),
                modifiedAt: manifest.updatedAt
            )
            files.append(RemoteRecordingBundleFile(descriptor: descriptor, data: fileData))
        }

        return RemoteRecordingBundle(manifest: manifest, files: files, changeTag: changeTag)
    }
}
#endif
