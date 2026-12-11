import Foundation
import WimmDomain

/// A note the iPhone share extension made and sent to iCloud itself, so the
/// Mac has it within seconds instead of on the app's next foreground.
///
/// The extension never touches the sync ledger (`SyncStateStore` lives in the
/// app's memory and journal; a second writer would lose entries). It leaves
/// one file per note in `sync/share_handoff/` instead: written before the
/// upload (no change tag: "queue it"), rewritten after it (with the tag:
/// "already in iCloud"). The app's sync engine takes them over at the start
/// of every pass (`CloudRecordingSyncService.adoptShareHandoffs`).
public struct ShareUploadHandoff: Codable, Equatable, Sendable {
    public var syncId: String
    /// Library-relative path of the note's primary file.
    public var relativePath: String
    /// Set once the record is in iCloud.
    public var changeTag: String?
    public var uploadedAt: Date?
    /// The note's local version when it went up (`localVersion(of:)`).
    public var localModifiedAt: Date?

    public init(
        syncId: String,
        relativePath: String,
        changeTag: String? = nil,
        uploadedAt: Date? = nil,
        localModifiedAt: Date? = nil
    ) {
        self.syncId = syncId
        self.relativePath = relativePath
        self.changeTag = changeTag
        self.uploadedAt = uploadedAt
        self.localModifiedAt = localModifiedAt
    }

    public static func directory() -> URL {
        StoragePaths.baseDirectory()
            .appendingPathComponent("sync", isDirectory: true)
            .appendingPathComponent("share_handoff", isDirectory: true)
    }

    static func url(for syncId: String) -> URL {
        directory().appendingPathComponent(syncId + ".json")
    }

    func write() throws {
        try FileManager.default.createDirectory(at: Self.directory(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: Self.url(for: syncId), options: .atomic)
    }

    /// Every handoff waiting, with its file. An unreadable one is removed.
    static func pending() -> [(handoff: ShareUploadHandoff, file: URL)] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory(), includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let handoff = try? decoder.decode(ShareUploadHandoff.self, from: data)
            else {
                try? FileManager.default.removeItem(at: file)
                return nil
            }
            return (handoff, file)
        }
    }

    /// The extension's whole job after the import: note the handoff, send the
    /// note, note the result. Returns whether it reached iCloud. On a failure
    /// (offline, killed) the first handoff stays and the app sends the note.
    @discardableResult
    public static func upload(
        noteURL: URL,
        transport: any CloudRecordingSyncTransport,
        builder: RecordingBundleBuilder = RecordingBundleBuilder()
    ) async -> Bool {
        let started = Date()
        do {
            let bundle = try builder.build(for: noteURL, assignSyncID: true)
            let syncId = bundle.manifest.syncId
            let relative = FileStore.relativePath(for: noteURL)
            try ShareUploadHandoff(syncId: syncId.rawValue, relativePath: relative).write()
            // Read after build: ensureSyncID may have just touched the sidecar.
            let version = CloudRecordingSyncService.localVersion(of: noteURL)
            let result = try await transport.uploadReporting(bundle: bundle)
            try ShareUploadHandoff(
                syncId: syncId.rawValue,
                relativePath: relative,
                changeTag: result.changeTag,
                uploadedAt: Date(),
                localModifiedAt: version
            ).write()
            log(CloudRecordingSyncService.transferLine(
                "uploaded", syncId: syncId,
                files: result.sent.map { ($0.role, $0.byteSize) },
                skipped: result.skipped,
                seconds: Date().timeIntervalSince(started),
                extra: "new from=share"
            ))
            return true
        } catch {
            log("[CloudSync] share upload \(noteURL.lastPathComponent) failed, the app sends it: \(error)")
            return false
        }
    }
}

extension CloudRecordingSyncService {
    /// Takes over the notes the share extension made (`ShareUploadHandoff`):
    /// one it sent is recorded as uploaded, one it could not send is queued.
    /// A note the ledger already holds (its push came back first and the
    /// download found it on disk) is left as the ledger has it.
    @discardableResult
    public func adoptShareHandoffs() async -> Int {
        var adopted = 0
        for (handoff, file) in ShareUploadHandoff.pending() {
            let syncId = SyncRecordingID(rawValue: handoff.syncId)
            let noteURL = FileStore.resolveRelativePath(handoff.relativePath)
            do {
                if await stateStore.entry(for: syncId) == nil,
                   FileManager.default.fileExists(atPath: noteURL.path) {
                    try await stateStore.enqueueUpload(syncId: syncId, localURL: noteURL, updatedAt: handoff.uploadedAt ?? Date())
                    if let tag = handoff.changeTag {
                        try await stateStore.markUploaded(
                            syncId,
                            changeTag: tag,
                            updatedAt: handoff.uploadedAt ?? Date(),
                            localModifiedAt: handoff.localModifiedAt
                        )
                    }
                    adopted += 1
                }
                try? FileManager.default.removeItem(at: file)
            } catch {
                // The ledger refused (unusable): keep the handoff for the next pass.
                log("[CloudSync] share handoff \(handoff.syncId) not adopted: \(error)")
            }
        }
        return adopted
    }
}
