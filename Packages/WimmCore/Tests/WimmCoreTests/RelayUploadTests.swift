import CloudKit
import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// A note or task draft saved through the phone relay goes to iCloud from
/// the notification extension itself (`VoiceNoteCreate.upload`); the hand-off
/// stays the app's fallback.
final class RelayUploadTests: XCTestCase {
    private var base: URL!
    private let text = "Сверь расписание парома на субботу."

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-relay-upload-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", base.path, 1)
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        try FileStore.ensureDirectoryExists()
        try FileManager.default.createDirectory(at: FileStore.trashDirectory(), withIntermediateDirectories: true)
    }

    override func tearDown() {
        unsetenv("WIMM_BASE_DIR")
        unsetenv("WIMM_PRIVATE_MODE")
        try? FileManager.default.removeItem(at: base)
    }

    private func notes() throws -> [URL] {
        try FileManager.default
            .contentsOfDirectory(at: FileStore.recordingsDirectory(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
    }

    private func handoffs() -> [ShareUploadHandoff] {
        ShareUploadHandoff.pending().map(\.handoff)
    }

    func testDraftGoesUpOnceAndTheAppOnlyAdoptsIt() async throws {
        let reply = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        let note = try XCTUnwrap(try notes().first)
        let syncId = try XCTUnwrap(RecordingSyncMetadata.readSyncID(for: note))
        let sidecar = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: note))

        let transport = RelayFakeTransport()
        let sent = await VoiceNoteCreate.upload(id: reply.id, transport: transport, within: 5)
        XCTAssertTrue(sent)
        XCTAssertEqual(transport.uploaded, [syncId])
        XCTAssertEqual(handoffs().map(\.syncId), [syncId.rawValue])
        XCTAssertEqual(handoffs().first?.changeTag, "relay-fake-tag")
        XCTAssertEqual(try Data(contentsOf: FileStore.metadataURL(forRecordingURL: note)), sidecar,
                       "the upload never rewrites the sidecar")

        // The assistant lost the reply and asks again: the same draft, the
        // mark of the finished upload kept, nothing sent a second time.
        let again = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        XCTAssertTrue(again.repeated)
        XCTAssertEqual(handoffs().first?.changeTag, "relay-fake-tag")
        let repeated = await VoiceNoteCreate.upload(id: again.id, transport: transport, within: 5)
        XCTAssertTrue(repeated)
        XCTAssertEqual(transport.uploaded, [syncId])

        // The app's next pass records the upload and sends nothing.
        let state = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let appTransport = RelayFakeTransport()
        let service = CloudRecordingSyncService(stateStore: state, transport: appTransport)
        try await service.syncNow(recentOnly: true)
        XCTAssertEqual(appTransport.uploaded, [])
        let entry = await state.entry(for: syncId)
        XCTAssertEqual(entry?.status, .uploaded)
        XCTAssertEqual(handoffs().count, 0)
        XCTAssertEqual(PhoneTaskDraft.item(at: note)?.id.uuidString, syncId.rawValue)

        // A repeat after that: the note is the ledger's, the extension leaves
        // no hand-off and sends nothing.
        let late = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        XCTAssertTrue(late.repeated)
        XCTAssertEqual(handoffs().count, 0)
        let resent = await VoiceNoteCreate.upload(id: late.id, transport: transport, within: 5)
        XCTAssertFalse(resent)
        XCTAssertEqual(transport.uploaded, [syncId])
    }

    /// The deadline passed, the upload ended later: its result is still noted
    /// and the app sends nothing.
    func testAnUploadThatEndsAfterTheDeadlineStillMarksTheHandOff() async throws {
        let reply = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        let syncId = try XCTUnwrap(RecordingSyncMetadata.readSyncID(for: try XCTUnwrap(try notes().first)))
        let transport = RelayFakeTransport()
        transport.slow = true

        let sent = await VoiceNoteCreate.upload(id: reply.id, transport: transport, within: 0.2)
        XCTAssertFalse(sent)
        XCTAssertNil(handoffs().first?.changeTag)

        transport.slow = false
        for _ in 0..<100 where handoffs().first?.changeTag == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(handoffs().first?.changeTag, "relay-fake-tag")

        let state = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let appTransport = RelayFakeTransport()
        try await CloudRecordingSyncService(stateStore: state, transport: appTransport).syncNow(recentOnly: true)
        XCTAssertEqual(appTransport.uploaded, [])
        let entry = await state.entry(for: syncId)
        XCTAssertEqual(entry?.status, .uploaded)
    }

    /// The upload was refused, the hand-off has no tag: iCloud may still hold
    /// the note, so trashing it sends the tombstone.
    func testTrashingARelayNoteWhoseUploadFailedStillTellsTheCloud() async throws {
        let reply = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        let note = try XCTUnwrap(try notes().first)
        let syncId = try XCTUnwrap(RecordingSyncMetadata.readSyncID(for: note))
        let transport = RelayFakeTransport()
        transport.uploadError = CocoaError(.userCancelled)
        let sent = await VoiceNoteCreate.upload(id: reply.id, transport: transport, within: 5)
        XCTAssertFalse(sent)
        transport.uploadError = nil

        let state = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let service = CloudRecordingSyncService(stateStore: state, transport: transport)
        let moved = await TrashRepository().moveToTrash(file: note)
        let trashed = try XCTUnwrap(moved)
        let outcome = try await service.markTrashedReporting(trashedURL: trashed, originalURL: note)
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(transport.deleted, [syncId])

        try await service.syncNow(recentOnly: true)
        XCTAssertEqual(handoffs().count, 0)
        XCTAssertEqual(transport.uploaded, [])
    }

    func testPlainNoteLeavesAHandOffAndGoesUpToo() async throws {
        let receipt = try VoiceNoteCreate.save(.init(title: "Калитка", markdown: "У зелёной калитки семь ступеней."))
        let note = try XCTUnwrap(try notes().first)
        let syncId = try XCTUnwrap(RecordingSyncMetadata.readSyncID(for: note))
        XCTAssertEqual(handoffs().map(\.syncId), [syncId.rawValue])
        XCTAssertNil(handoffs().first?.changeTag)
        XCTAssertNil(RecordingSyncMetadata.readExplicitSyncID(for: note))

        let transport = RelayFakeTransport()
        let sent = await VoiceNoteCreate.upload(id: receipt.id, transport: transport, within: 5)
        XCTAssertTrue(sent)
        XCTAssertEqual(transport.uploaded, [syncId])
        XCTAssertNotNil(handoffs().first?.changeTag)
    }

    func testNothingIsSentForAnUnknownNoteOrInPrivateMode() async throws {
        let reply = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        let transport = RelayFakeTransport()

        let unknown = await VoiceNoteCreate.upload(id: UUID().uuidString, transport: transport, within: 5)
        XCTAssertFalse(unknown)

        setenv("WIMM_PRIVATE_MODE", "1", 1)
        let hidden = await VoiceNoteCreate.upload(id: reply.id, transport: transport, within: 5)
        XCTAssertFalse(hidden)
        setenv("WIMM_PRIVATE_MODE", "0", 1)

        try FileManager.default.removeItem(at: try XCTUnwrap(try notes().first))
        let gone = await VoiceNoteCreate.upload(id: reply.id, transport: transport, within: 5)
        XCTAssertFalse(gone)

        XCTAssertEqual(transport.uploaded, [])
        XCTAssertNil(handoffs().first?.changeTag)
    }

    func testAStuckUploadGivesUpAtTheDeadlineAndKeepsTheHandOff() async throws {
        let reply = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        let transport = RelayFakeTransport()
        transport.stuck = true

        let started = Date()
        let sent = await VoiceNoteCreate.upload(id: reply.id, transport: transport, within: 0.3)
        XCTAssertFalse(sent)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(handoffs().count, 1)
        XCTAssertNil(handoffs().first?.changeTag)

        // Let the abandoned upload end before the test's folder goes away.
        transport.stuck = false
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    func testRetryAfterStopsTheNextExtensionUpload() async throws {
        let first = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        let transport = RelayFakeTransport()
        transport.uploadError = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: NSNumber(value: 120.0)])

        let refused = await VoiceNoteCreate.upload(id: first.id, transport: transport, within: 5)
        XCTAssertFalse(refused)
        XCTAssertEqual(transport.attempts, 1)
        let until = try XCTUnwrap(ShareUploadHandoff.throttledUntil())
        XCTAssertEqual(until.timeIntervalSinceNow, 120, accuracy: 5)

        // Another relay write inside that time is saved and left to the app.
        transport.uploadError = nil
        let second = try VoiceNoteCreate.save(.init(title: "Калитка", markdown: "У зелёной калитки семь ступеней."))
        let waiting = await VoiceNoteCreate.upload(id: second.id, transport: transport, within: 5)
        XCTAssertFalse(waiting)
        XCTAssertEqual(transport.attempts, 1)
        XCTAssertEqual(handoffs().count, 2)
        XCTAssertTrue(handoffs().allSatisfy { $0.changeTag == nil })

        // The app's own upload pass waits for the same time.
        let state = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let service = CloudRecordingSyncService(stateStore: state, transport: transport)
        try await service.syncNow(recentOnly: true)
        XCTAssertEqual(transport.attempts, 1)
        XCTAssertEqual(handoffs().count, 0, "the pass took both notes into its queue")

        // A time that has passed, or one no retry-after can name, is not believed.
        ShareUploadHandoff.noteThrottle(until: Date().addingTimeInterval(-1))
        XCTAssertNil(ShareUploadHandoff.throttledUntil())
        ShareUploadHandoff.noteThrottle(until: Date().addingTimeInterval(7200))
        XCTAssertNil(ShareUploadHandoff.throttledUntil())
        let third = try VoiceNoteCreate.save(.init(title: "Фикус", markdown: "Полить фикус в четверг."))
        let sent = await VoiceNoteCreate.upload(id: third.id, transport: transport, within: 5)
        XCTAssertTrue(sent)
    }

    /// Trashed on the phone before the app adopted the hand-off: the Mac may
    /// already have the note, so the tombstone goes out.
    func testTrashingARelayNoteBeforeAdoptionStillTellsTheCloud() async throws {
        let reply = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true })
        let note = try XCTUnwrap(try notes().first)
        let syncId = try XCTUnwrap(RecordingSyncMetadata.readSyncID(for: note))
        let transport = RelayFakeTransport()
        let sent = await VoiceNoteCreate.upload(id: reply.id, transport: transport, within: 5)
        XCTAssertTrue(sent)

        let state = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let service = CloudRecordingSyncService(stateStore: state, transport: transport)
        let moved = await TrashRepository().moveToTrash(file: note)
        let trashed = try XCTUnwrap(moved)
        let outcome = try await service.markTrashedReporting(trashedURL: trashed, originalURL: note)

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(transport.deleted, [syncId])

        // The pass after it drops the hand-off and never sends the trashed note.
        try await service.syncNow(recentOnly: true)
        XCTAssertEqual(handoffs().count, 0)
        XCTAssertEqual(transport.uploaded, [syncId])
    }
}

private final class RelayFakeTransport: CloudRecordingSyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [SyncRecordingID] = []
    private var removed: [SyncRecordingID] = []
    private var tries = 0
    private var failure: Error?
    private var held = false
    private var delayed = false

    var uploaded: [SyncRecordingID] { lock.withLock { sent } }
    var deleted: [SyncRecordingID] { lock.withLock { removed } }
    var attempts: Int { lock.withLock { tries } }
    var uploadError: Error? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    /// While true an upload neither returns nor fails.
    var stuck: Bool {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }

    /// While true an upload waits, then goes through.
    var slow: Bool {
        get { lock.withLock { delayed } }
        set { lock.withLock { delayed = newValue } }
    }

    func upload(bundle: LocalRecordingBundle) async throws -> String? {
        lock.withLock { tries += 1 }
        while slow { try await Task.sleep(nanoseconds: 20_000_000) }
        if stuck {
            while stuck { try await Task.sleep(nanoseconds: 20_000_000) }
            throw CocoaError(.userCancelled)
        }
        if let failure = uploadError { throw failure }
        lock.withLock { sent.append(bundle.manifest.syncId) }
        return "relay-fake-tag"
    }

    func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary] { [] }

    func fetchBundle(
        syncId: SyncRecordingID,
        skipping: @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool
    ) async throws -> RemoteRecordingBundle {
        throw RecordingSyncError.invalidCloudPayload("no such record")
    }

    func markDeleted(syncId: SyncRecordingID, updatedAt: Date) async throws {
        lock.withLock { removed.append(syncId) }
    }
}
