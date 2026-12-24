import Foundation
import os
import WimmDomain

/// A note an iPhone extension made and sent to iCloud itself, so the Mac has
/// it within seconds instead of on the app's next foreground: the share
/// extension for a shared item, the notification extension for a note or task
/// draft saved through the phone relay (`uploadSaved`).
///
/// An extension never touches the sync ledger (`SyncStateStore` lives in the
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

    /// "Queue it" for the app's sync pass, once per note: a repeated save finds
    /// the hand-off still waiting, or the app has taken the note over and it
    /// is the ledger's.
    static func leave(for file: URL) {
        // `recordingId` is already the sync id; `ensureSyncID` would rewrite the sidecar.
        guard let id = RecordingSyncMetadata.readSyncID(for: file), !waiting(for: id.rawValue).exists else { return }
        try? ShareUploadHandoff(syncId: id.rawValue, relativePath: FileStore.relativePath(for: file)).write()
    }

    /// Sends a note saved through the relay to iCloud now, so the Mac has it
    /// without the app being opened. For the notification extension, after its
    /// reply to the relay: false in private mode or when iCloud did not take
    /// the note within `seconds`; the hand-off then stays for the app. Only a
    /// note whose hand-off still waits without a change tag is sent: one
    /// already sent answers true, one the app has taken over answers false,
    /// and neither is sent again.
    public static func uploadSaved(_ file: URL, transport: any CloudRecordingSyncTransport,
                                   within seconds: TimeInterval) async -> Bool {
        guard FileManager.default.fileExists(atPath: file.path),
              (try? PrivateMode.checkCloudEgress(provider: "iCloud")) != nil,
              let syncId = RecordingSyncMetadata.readSyncID(for: file) else { return false }
        let waiting = Self.waiting(for: syncId.rawValue)
        if waiting.uploaded { return true }
        guard waiting.exists else { return false }
        return await upload(noteURL: file, transport: transport, from: "relay", within: seconds)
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

    /// Whether a handoff for this note waits for the app, and whether it
    /// already carries the change tag of a finished upload.
    static func waiting(for syncId: String) -> (exists: Bool, uploaded: Bool) {
        guard let data = try? Data(contentsOf: url(for: syncId)) else { return (false, false) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (true, (try? decoder.decode(ShareUploadHandoff.self, from: data))?.changeTag != nil)
    }

    /// Until when CloudKit asked this device to send no upload (its
    /// retry-after). An extension lives for one upload, so the time is a file
    /// the app's upload pass reads and writes too. Retry-after is capped at
    /// an hour: a time further ahead is not believed.
    static func throttleFile() -> URL {
        StoragePaths.baseDirectory()
            .appendingPathComponent("sync", isDirectory: true)
            .appendingPathComponent("upload_retry_after")
    }

    static func throttledUntil(now: Date = Date()) -> Date? {
        guard let text = try? String(contentsOf: throttleFile(), encoding: .utf8),
              let seconds = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        let until = Date(timeIntervalSince1970: seconds)
        return until > now && until.timeIntervalSince(now) <= 3660 ? until : nil
    }

    static func noteThrottle(until: Date) {
        try? FileManager.default.createDirectory(at: throttleFile().deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? Data(String(Int(until.timeIntervalSince1970.rounded(.up))).utf8)
            .write(to: throttleFile(), options: .atomic)
    }

    /// The extension's whole job after the import: note the handoff, send the
    /// note, note the result. Returns whether it reached iCloud. On a failure
    /// (offline, killed, asked to wait) the first handoff stays and the app
    /// sends the note. `origin` names the extension in the log.
    @discardableResult
    public static func upload(
        noteURL: URL,
        transport: any CloudRecordingSyncTransport,
        builder: RecordingBundleBuilder = RecordingBundleBuilder(),
        from origin: String = "share"
    ) async -> Bool {
        let started = Date()
        do {
            let bundle = try builder.build(for: noteURL, assignSyncID: true)
            let syncId = bundle.manifest.syncId
            let relative = FileStore.relativePath(for: noteURL)
            try ShareUploadHandoff(syncId: syncId.rawValue, relativePath: relative).write()
            if throttledUntil() != nil {
                log("[CloudSync] \(origin) upload \(noteURL.lastPathComponent) waits: iCloud asked to retry later, the app sends it")
                return false
            }
            let result = try await transport.uploadReporting(bundle: bundle)
            try ShareUploadHandoff(
                syncId: syncId.rawValue,
                relativePath: relative,
                changeTag: result.changeTag,
                uploadedAt: result.updatedAt ?? Date(),
                localModifiedAt: bundle.version
            ).write()
            log(CloudRecordingSyncService.transferLine(
                "uploaded", syncId: syncId,
                files: result.sent.map { ($0.role, $0.byteSize) },
                skipped: result.skipped,
                seconds: Date().timeIntervalSince(started),
                extra: "new from=\(origin)"
            ))
            return true
        } catch {
            if let wait = CloudRecordingSyncService.retryAfter(error) {
                noteThrottle(until: Date().addingTimeInterval(wait))
            }
            log("[CloudSync] \(origin) upload \(noteURL.lastPathComponent) failed, the app sends it: \(error)")
            return false
        }
    }

    /// The same upload for an extension with little time left: false once
    /// `seconds` have passed. The upload is not stopped then; if the process
    /// lives long enough it still notes its result in the handoff.
    public static func upload(
        noteURL: URL,
        transport: any CloudRecordingSyncTransport,
        from origin: String,
        within seconds: TimeInterval
    ) async -> Bool {
        let answered = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let answer: @Sendable (Bool) -> Void = { value in
                let first = answered.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: value) }
            }
            Task.detached(priority: .userInitiated) {
                answer(await Self.upload(noteURL: noteURL, transport: transport, from: origin))
            }
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                answer(false)
            }
        }
    }
}

extension CloudRecordingSyncService {
    /// Takes over the notes an extension made (`ShareUploadHandoff`):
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
                    // Not the time of adoption: `receive` would take that for a restore after a deletion elsewhere.
                    try await stateStore.enqueueUpload(syncId: syncId, localURL: noteURL,
                                                       updatedAt: handoff.uploadedAt ?? FileStore.fileModificationDate(noteURL))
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
