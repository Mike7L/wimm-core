import CryptoKit
import Foundation
import os
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif

// The personal document travels to the phone as one read-only snapshot
// (docs/Vision_Document_iPhone_Mac_2026-11-02.md, step 1). The Mac is the only
// writer: it publishes the file whenever its content changes, and the iPhone
// keeps the latest copy in its library. Nothing is ever written back.

/// What the cloud says about the published copy; the text travels separately.
public struct PersonalDocumentSnapshotInfo: Codable, Equatable, Sendable {
    public static let kind = "personalDocument"

    public var kind: String = Self.kind
    public var version: Int = 1
    public let sha256: String
    public let byteCount: Int
    public let fileName: String
    public let publishedAt: Date
    public let originDeviceId: String
    /// What a reader needs to know before fetching the payload (the secretary
    /// workspace's version ids); absent on the document and the review queue.
    public var detail: [String: String]?

    public init(kind: String = Self.kind, sha256: String, byteCount: Int, fileName: String,
                publishedAt: Date, originDeviceId: String, detail: [String: String]? = nil) {
        self.kind = kind
        self.sha256 = sha256
        self.byteCount = byteCount
        self.fileName = fileName
        self.publishedAt = publishedAt
        self.originDeviceId = originDeviceId
        self.detail = detail
    }

    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// One file the Mac publishes for the phone to read: the document itself, or
/// a workspace file beside it (`secretary/review_queue.md`). Each travels as
/// its own fixed-name record and lands in its own pair of cache files.
public struct PersonalDocumentChannel: Sendable, Equatable {
    public let kind: String
    public let recordName: String
    /// Base name of the reader's cache files (`<name>.md`, `<name>.json`).
    public let cacheName: String

    public static let document = PersonalDocumentChannel(
        kind: PersonalDocumentSnapshotInfo.kind, recordName: "wimm-personal-document", cacheName: "snapshot")
    /// The secretary's open questions (screen 9 on the iPhone).
    public static let reviewQueue = PersonalDocumentChannel(
        kind: "reviewQueue", recordName: "wimm-review-queue", cacheName: "review_queue")
    /// The Mac's secretary workspace as one archive, for a phone that runs passes
    /// itself (`SecretaryWorkspaceSync` in `WimmSecretary`). The Mac writes it.
    public static let secretaryWorkspace = PersonalDocumentChannel(
        kind: "secretaryWorkspace", recordName: "wimm-secretary-workspace", cacheName: "secretary_workspace")
    /// What the phone's own passes changed, on its way back to the Mac. The phone writes it.
    public static let secretaryResult = PersonalDocumentChannel(
        kind: "secretaryResult", recordName: "wimm-secretary-result", cacheName: "secretary_result")
}

public protocol PersonalDocumentSnapshotTransport: Sendable {
    func publish(_ info: PersonalDocumentSnapshotInfo, text: Data) async throws
    /// nil when nothing was published yet.
    func fetchInfo() async throws -> PersonalDocumentSnapshotInfo?
    func fetchSnapshot() async throws -> (PersonalDocumentSnapshotInfo, Data)?
}

/// `<library>/PersonalDocument/`: the reader's copy (`snapshot.md` + `.json`)
/// and the publisher's record of what it last sent (`published.json`).
public struct PersonalDocumentSnapshotCache: Sendable {
    public let directory: URL
    public let name: String

    public init(directory: URL = StoragePaths.baseDirectory().appendingPathComponent("PersonalDocument", isDirectory: true),
                name: String = PersonalDocumentChannel.document.cacheName) {
        self.directory = directory
        self.name = name
    }

    public init(channel: PersonalDocumentChannel) {
        self.init(name: channel.cacheName)
    }

    private var textURL: URL { directory.appendingPathComponent("\(name).md") }
    private var infoURL: URL { directory.appendingPathComponent("\(name).json") }
    private var publishedURL: URL {
        directory.appendingPathComponent(name == PersonalDocumentChannel.document.cacheName
                                          ? "published.json" : "\(name).published.json")
    }

    public func load() -> (info: PersonalDocumentSnapshotInfo, text: String)? {
        guard let info = Self.read(infoURL),
              let data = try? Data(contentsOf: textURL),
              PersonalDocumentSnapshotInfo.digest(data) == info.sha256,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return (info, text)
    }

    public var info: PersonalDocumentSnapshotInfo? { Self.read(infoURL) }

    /// Whether the text file is there at the size `info` names: one `stat`,
    /// without reading and hashing the copy (`load` does that).
    func holdsText(of info: PersonalDocumentSnapshotInfo) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: textURL.path))?[.size] as? NSNumber else {
            return false
        }
        return size.intValue == info.byteCount
    }

    public var exists: Bool {
        guard let info else { return false }
        return holdsText(of: info)
    }

    /// Marks the cached document copy readable after first unlock so background
    /// app extensions can read it while the iPhone screen is locked.
    public func ensureReadableAfterFirstUnlock() {
        #if os(iOS)
        let fm = FileManager.default
        for url in [textURL, infoURL] where fm.fileExists(atPath: url.path) {
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        }
        #endif
    }

    /// Text first, info last: a reader that sees the new info finds the new text.
    func store(_ info: PersonalDocumentSnapshotInfo, text: Data) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try text.write(to: textURL, options: options)
        try JSONEncoder.wimmSyncEncoder.encode(info).write(to: infoURL, options: options)
    }

    var published: PersonalDocumentSnapshotInfo? { Self.read(publishedURL) }

    func recordPublished(_ info: PersonalDocumentSnapshotInfo) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder.wimmSyncEncoder.encode(info).write(to: publishedURL, options: .atomic)
    }

    private static func read(_ url: URL) -> PersonalDocumentSnapshotInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.wimmSyncDecoder.decode(PersonalDocumentSnapshotInfo.self, from: data)
    }
}

public actor PersonalDocumentSync {
    public enum Role: Sendable {
        /// Publishes the file the closure names (nil: no document chosen).
        case publisher(source: @Sendable () -> URL?)
        case reader
    }

    private let transport: any PersonalDocumentSnapshotTransport
    private let role: Role
    public nonisolated let channel: PersonalDocumentChannel
    public nonisolated let cache: PersonalDocumentSnapshotCache
    private let deviceID: String
    private let now: @Sendable () -> Date
    /// The publisher's last read: the file's stamp before reading and the
    /// hash of what was read. Memory only, so a fresh process reads once.
    private var lastRead: (stamp: SyncFileStamp, sha256: String)?
    /// How often the publisher read the whole file (tests).
    private(set) var contentReads = 0

    public init(
        transport: any PersonalDocumentSnapshotTransport,
        role: Role,
        channel: PersonalDocumentChannel = .document,
        cache: PersonalDocumentSnapshotCache? = nil,
        deviceID: String = RecordingSyncDeviceIdentity.currentDeviceID(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.transport = transport
        self.role = role
        self.channel = channel
        self.cache = cache ?? PersonalDocumentSnapshotCache(channel: channel)
        self.deviceID = deviceID
        self.now = now
    }

    /// Runs with every recording sync; a failure only waits for the next one.
    public func syncNow() async {
        do {
            switch role {
            case .publisher: _ = try await publishIfChanged()
            case .reader: _ = try await refresh()
            }
        } catch {
            log("[DocumentSync] \(error)")
        }
    }

    /// Returns whether a new copy went up. A file whose stamp (path, inode,
    /// size, modification time) is the one last read, and whose text is the
    /// published one, costs a `stat` and the small published record: the
    /// document (~800 KB, every 15 s) is not read or hashed again.
    @discardableResult
    public func publishIfChanged() async throws -> Bool {
        guard case .publisher(let source) = role, let url = source() else { return false }
        // Stamped before reading: a write in between leaves an older stamp
        // beside the newer hash, so the next run reads again.
        let stamp = SyncFileStamp(url: url)
        if let stamp, let lastRead, lastRead.stamp == stamp,
           cache.published?.sha256 == lastRead.sha256 {
            return false
        }
        let data = try Self.coordinatedRead(url)
        contentReads += 1
        let sha = PersonalDocumentSnapshotInfo.digest(data)
        lastRead = stamp.map { (stamp: $0, sha256: sha) }
        if cache.published?.sha256 == sha { return false }
        // First run on this Mac, or the published record was lost: ask the
        // cloud before sending 400 KB it may already hold.
        if let remote = try await transport.fetchInfo(), remote.sha256 == sha {
            try cache.recordPublished(remote)
            return false
        }
        let info = PersonalDocumentSnapshotInfo(
            kind: channel.kind, sha256: sha, byteCount: data.count, fileName: url.lastPathComponent,
            publishedAt: now(), originDeviceId: deviceID
        )
        try await transport.publish(info, text: data)
        try cache.recordPublished(info)
        log("[DocumentSync] published \(url.lastPathComponent) (\(data.count) bytes)")
        return true
    }

    /// Returns whether the local copy changed. Unchanged costs one small fetch.
    @discardableResult
    public func refresh() async throws -> Bool {
        guard let remote = try await transport.fetchInfo(), remote.kind == channel.kind else { return false }
        // The copy was hash-checked when stored; an unchanged one is not read again.
        if let local = cache.info, local.sha256 == remote.sha256, cache.holdsText(of: local) { return false }
        guard let (info, data) = try await transport.fetchSnapshot() else { return false }
        guard PersonalDocumentSnapshotInfo.digest(data) == info.sha256 else {
            throw RecordingSyncError.invalidCloudPayload("personal document hash mismatch")
        }
        try cache.store(info, text: data)
        return true
    }

    static func coordinatedRead(_ url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { target in
            result = Result { try Data(contentsOf: target) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    // MARK: - Live

    /// One per app, built by `CloudRecordingSyncService.live()` beside the
    /// recording sync. The Mac publishes, every other platform reads.
    public static func live() -> PersonalDocumentSync? { CloudRecordingSyncService.live()?.documentSync }
    public static func liveReviewQueue() -> PersonalDocumentSync? { CloudRecordingSyncService.live()?.reviewQueueSync }

    /// The cloud record of one channel, for sync code outside this module; nil
    /// where the app has no live sync (tests, a build without CloudKit).
    public static func liveTransport(channel: PersonalDocumentChannel) -> (any PersonalDocumentSnapshotTransport)? {
        #if canImport(CloudKit)
        guard let container = CloudRecordingSyncService.liveContainerIdentifier else { return nil }
        return CloudKitPersonalDocumentTransport(containerIdentifier: container, channel: channel)
        #else
        return nil
        #endif
    }

    static func makeLive(containerIdentifier: String, channel: PersonalDocumentChannel = .document) -> PersonalDocumentSync? {
        #if canImport(CloudKit)
        let transport = CloudKitPersonalDocumentTransport(containerIdentifier: containerIdentifier, channel: channel)
        #if os(macOS)
        let isQueue = channel == .reviewQueue
        let source: @Sendable () -> URL? = {
            isQueue ? PersonalDocumentLocation.reviewQueue() : PersonalDocumentLocation.current()
        }
        return PersonalDocumentSync(transport: transport, role: .publisher(source: source), channel: channel)
        #else
        return PersonalDocumentSync(transport: transport, role: .reader, channel: channel)
        #endif
        #else
        return nil
        #endif
    }
}

/// A file's identity and version as `stat` reports them. Equal stamps mean
/// the file was not replaced or written since (APFS keeps nanoseconds), so
/// what was read under the stamp still holds.
struct SyncFileStamp: Equatable, Sendable {
    let path: String
    let inode: UInt64
    let size: Int64
    let seconds: Int
    let nanoseconds: Int

    /// nil when the file cannot be stat'ed (gone, no access).
    init?(url: URL) {
        let path = url.path
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        self.path = path
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        seconds = Int(info.st_mtimespec.tv_sec)
        nanoseconds = Int(info.st_mtimespec.tv_nsec)
    }
}

#if os(macOS)
/// The document the Mac apps have open. Wimm and Studio share one defaults
/// domain, so either app finds the other's choice; Studio's wins.
public enum PersonalDocumentLocation {
    public static let bookmarkKeys = ["WimmStudio.documentBookmark", "PersonalDocument.fileBookmark"]

    public static func current(defaults: UserDefaults = .standard) -> URL? {
        guard !StoragePaths.isTestProcess else { return nil }
        for key in bookmarkKeys {
            guard let data = defaults.data(forKey: key) else { continue }
            let known = resolved.withLock { $0.url(for: data, now: Date()) }
            if let known { return known }
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale) {
                resolved.withLock { $0.remember(url, for: data, now: Date()) }
                return url
            }
        }
        let conventional = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Projects/_ME/docs/me_structured.md")
        return FileManager.default.fileExists(atPath: conventional.path) ? conventional : nil
    }

    private static let resolved = OSAllocatedUnfairLock(initialState: ResolvedBookmark())

    /// The last bookmark resolved and where it led. One sync pass asks for the
    /// document three times within a moment (the document, the review queue,
    /// the secretary workspace) and each resolution is a round trip to the
    /// system's bookmark service: the answer is kept for those few seconds.
    /// Short enough that a renamed or moved document is found by the next
    /// pass, and never used for another bookmark or once the file is gone.
    struct ResolvedBookmark: Sendable {
        static let lifetime: TimeInterval = 10

        private var bookmark: Data?
        private var location: URL?
        private var resolvedAt = Date.distantPast

        func url(for bookmark: Data, now: Date) -> URL? {
            guard let location, self.bookmark == bookmark,
                  now >= resolvedAt, now.timeIntervalSince(resolvedAt) < Self.lifetime,
                  FileManager.default.fileExists(atPath: location.path) else { return nil }
            return location
        }

        mutating func remember(_ url: URL, for bookmark: Data, now: Date) {
            self.bookmark = bookmark
            location = url
            resolvedAt = now
        }
    }

    /// `secretary/review_queue.md` of the workspace that holds the document
    /// (`<workspace>/docs/<doc>.md`); nil when the workspace has none.
    public static func reviewQueue(defaults: UserDefaults = .standard) -> URL? {
        guard let document = current(defaults: defaults) else { return nil }
        let queue = document.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("secretary/review_queue.md")
        return FileManager.default.fileExists(atPath: queue.path) ? queue : nil
    }
}
#endif

#if canImport(CloudKit)
/// One record in the existing `RecordingBundle` type, under a fixed name.
/// Both clients are on the Production schema, which takes no new record
/// types or fields without a deploy from the CloudKit Console, so the
/// snapshot reuses fields that already exist there. It never sets
/// `updatedAt`: recording sync finds bundles only through
/// `updatedAt > …` queries (and drops a result without it), so old and new
/// builds alike never see this record as a note. Fetched only by its name.
final class CloudKitPersonalDocumentTransport: PersonalDocumentSnapshotTransport, @unchecked Sendable {
    private let recordID: CKRecord.ID
    private let channel: PersonalDocumentChannel
    private let database: CKDatabase

    init(containerIdentifier: String, channel: PersonalDocumentChannel = .document) {
        self.channel = channel
        recordID = CKRecord.ID(recordName: channel.recordName)
        database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
    }

    func publish(_ info: PersonalDocumentSnapshotInfo, text: Data) async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("wimm-personal-document-\(UUID().uuidString).md")
        try text.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }

        let record = CKRecord(recordType: "RecordingBundle", recordID: recordID)
        record["prefix"] = (channel == .document ? "personal-document" : channel.recordName) as CKRecordValue
        record["createdAt"] = info.publishedAt as NSDate
        record["originDeviceId"] = info.originDeviceId as CKRecordValue
        record["schemaVersion"] = info.version as CKRecordValue
        let json = try JSONEncoder.wimmSyncEncoder.encode(info)
        record["manifestJSON"] = String(decoding: json, as: UTF8.self) as CKRecordValue
        record["asset0"] = CKAsset(fileURL: file)
        record["asset0Name"] = info.fileName as CKRecordValue
        // .changedKeys: one writer, so no change-tag round trip is needed.
        let (results, _) = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
        _ = try results[recordID]?.get()
    }

    func fetchInfo() async throws -> PersonalDocumentSnapshotInfo? {
        guard let record = try await fetch(keys: ["manifestJSON"]) else { return nil }
        return try info(of: record)
    }

    func fetchSnapshot() async throws -> (PersonalDocumentSnapshotInfo, Data)? {
        guard let record = try await fetch(keys: ["manifestJSON", "asset0"]) else { return nil }
        guard let asset = record["asset0"] as? CKAsset, let url = asset.fileURL else {
            throw RecordingSyncError.invalidCloudPayload("personal document without text")
        }
        return (try info(of: record), try Data(contentsOf: url))
    }

    private func fetch(keys: [CKRecord.FieldKey]) async throws -> CKRecord? {
        do {
            let results = try await database.records(for: [recordID], desiredKeys: keys)
            return try results[recordID]?.get()
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private func info(of record: CKRecord) throws -> PersonalDocumentSnapshotInfo {
        guard let json = record["manifestJSON"] as? String,
              let info = try? JSONDecoder.wimmSyncDecoder.decode(PersonalDocumentSnapshotInfo.self, from: Data(json.utf8)),
              info.kind == channel.kind else {
            throw RecordingSyncError.invalidCloudPayload("personal document record without its info")
        }
        return info
    }
}
#endif
