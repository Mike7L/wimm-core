import Foundation
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif

/// The iPhone's event logs on their way to the Mac. Which files go, when, and what is done with those that come is
/// decided by the Rust core (`Rust/crates/wimm-core/src/device_logs.rs`); this makes the CloudKit calls that it asks for.
public actor DeviceLogSync {
    public enum Role: Sendable {
        /// The iPhone sends its own logs.
        case uploader
        /// The Mac collects every other device's logs.
        case collector
    }

    private let core: RustCore
    private let cloud: any DeviceLogCloud
    private let role: Role

    public init(core: RustCore, cloud: any DeviceLogCloud, role: Role) {
        self.core = core
        self.cloud = cloud
        self.role = role
    }

    static func makeLive(core: RustCore, containerIdentifier: String) -> DeviceLogSync? {
        #if canImport(CloudKit)
        #if os(macOS)
        let role = Role.collector
        #else
        let role = Role.uploader
        #endif
        return DeviceLogSync(core: core, cloud: CloudKitDeviceLogCloud(containerIdentifier: containerIdentifier), role: role)
        #else
        return nil
        #endif
    }

    /// Runs with every sync of notes; the core lets it do something once in half an hour. A failure waits for the next.
    public func syncNow(force: Bool = false) async {
        do {
            switch role {
            case .uploader: try await upload(force)
            case .collector: try await collect(force)
            }
        } catch {
            log("[CloudSync] device logs: \(error)")
        }
    }

    private func upload(_ force: Bool) async throws {
        guard !PrivateMode.isEnabled else { return }
        let plan = try await plan("logs_upload", force)
        guard let index = plan.index, let receipt = plan.receipt else { return }
        var isDone = false
        defer {
            let done: SyncDone? = try? core.sync(DeviceLogsSent(receipt: receipt, is_done: isDone))
            for line in done?.log ?? [] { log(line) }
        }
        for file in plan.files ?? [] {
            try await cloud.save(file)
        }
        if let old = plan.delete, !old.isEmpty { try await cloud.delete(old) }
        try await cloud.save(index)
        if plan.register == true { try await register() }
        isDone = true
    }

    /// Several devices write the list.
    private func register() async throws {
        for _ in 0..<3 {
            let isSaved = try await cloud.change("wimm-logs-devices") { known in
                let answer: DeviceLogRegister.Answer = try self.core.sync(DeviceLogRegister(known: known))
                return answer.save
            }
            if isSaved { return }
        }
        throw SyncError.keepsChanging
    }

    private func collect(_ force: Bool) async throws {
        var collected = 0
        for file in try await plan("logs_collect", force).files ?? [] {
            guard let receipt = file.receipt, let asset = try await cloud.asset(of: file.record) else { continue }
            let _: Empty = try withExtendedLifetime(asset) {
                try core.sync(DeviceLogArrived(receipt: receipt, path: asset.path))
            }
            collected += 1
        }
        if collected > 0 { log("[CloudSync] collected \(collected) device log(s)") }
    }

    /// Fetches the records that the core asks for until it has its plan.
    private func plan(_ op: String, _ force: Bool) async throws -> DeviceLogPlan {
        var records: [String: String?] = [:]
        while true {
            let plan: DeviceLogPlan = try core.sync(DeviceLogAsk(op: op, force: force, records: records))
            guard let missing = plan.fetch, missing.contains(where: { records[$0] == nil }) else { return plan }
            for name in missing { records.updateValue(try await cloud.manifest(of: name), forKey: name) }
        }
    }
}

/// A record to save with exactly these fields, or one to fetch.
public struct DeviceLogRecord: Decodable, Sendable {
    public let record: String
    public let fields: SyncPlan.Fields?
    public let assets: [SyncPlan.Asset]?
    let receipt: String?
}

struct DeviceLogPlan: Decodable {
    let fetch: [String]?
    let files: [DeviceLogRecord]?
    let delete: [String]?
    let index: DeviceLogRecord?
    let register: Bool?
    let receipt: String?
}

private struct DeviceLogAsk: RustCoreRequest {
    let op: String
    let force: Bool
    /// null: there is no such record.
    let records: [String: String?]
}

private struct DeviceLogsSent: RustCoreRequest {
    let op = "logs_uploaded"
    let receipt: String
    let is_done: Bool
}

private struct DeviceLogRegister: RustCoreRequest {
    let op = "logs_register"
    let known: String?
    struct Answer: Decodable { let save: DeviceLogRecord? }
}

private struct DeviceLogArrived: RustCoreRequest {
    let op = "logs_collected"
    let receipt: String
    let path: String
}

public protocol DeviceLogCloud: Sendable {
    /// `manifestJSON` of a record; nil when iCloud has no such record.
    func manifest(of record: String) async throws -> String?
    /// Over whatever is there: only one device writes these.
    func save(_ record: DeviceLogRecord) async throws
    func delete(_ records: [String]) async throws
    /// Saves what `make` returns over the version that it was given. False: another device saved meanwhile.
    func change(_ record: String, _ make: @Sendable (String?) throws -> DeviceLogRecord?) async throws -> Bool
    func asset(of record: String) async throws -> SyncAsset?
}

#if canImport(CloudKit)
final class CloudKitDeviceLogCloud: DeviceLogCloud, @unchecked Sendable {
    private let database: CKDatabase

    init(containerIdentifier: String) {
        database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
    }

    private func fetch(_ name: String, _ keys: [CKRecord.FieldKey]?) async throws -> CKRecord? {
        let id = CKRecord.ID(recordName: name)
        do {
            return try await database.records(for: [id], desiredKeys: keys)[id]?.get()
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private func save(_ record: CKRecord, _ policy: CKModifyRecordsOperation.RecordSavePolicy) async throws {
        let (results, _) = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: policy)
        _ = try results[record.recordID]?.get()
    }

    private static func filled(_ record: CKRecord, _ with: DeviceLogRecord) -> CKRecord {
        if let fields = with.fields {
            CloudKitSyncCloud.fill(record, with: SyncPlan(fields: fields, assets: with.assets ?? [], receipt: "", log: []))
        }
        return record
    }

    func manifest(of record: String) async throws -> String? {
        try await fetch(record, ["manifestJSON"]).map { $0["manifestJSON"] as? String ?? "" }
    }

    func save(_ record: DeviceLogRecord) async throws {
        try await save(Self.filled(CloudKitSyncCloud.newRecord(record.record), record), .changedKeys)
    }

    func delete(_ records: [String]) async throws {
        let (_, results) = try await database.modifyRecords(saving: [], deleting: records.map { CKRecord.ID(recordName: $0) })
        for (_, result) in results {
            if case .failure(let error as CKError) = result, error.code == .unknownItem { continue }
            _ = try result.get()
        }
    }

    func change(_ name: String, _ make: @Sendable (String?) throws -> DeviceLogRecord?) async throws -> Bool {
        let there = try await fetch(name, nil)
        guard let made = try make(there.map { $0["manifestJSON"] as? String ?? "" }) else { return true }
        do {
            try await save(Self.filled(there ?? CloudKitSyncCloud.newRecord(name), made), .ifServerRecordUnchanged)
            return true
        } catch let error as CKError where error.code == .serverRecordChanged {
            return false
        }
    }

    func asset(of record: String) async throws -> SyncAsset? {
        guard let record = try await fetch(record, ["asset0"]), let asset = record["asset0"] as? CKAsset, let file = asset.fileURL
        else { return nil }
        return SyncAsset(index: 0, path: file.path, role: nil, name: nil, relative: nil, holder: asset)
    }
}
#endif
