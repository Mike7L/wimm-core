import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// A file shared on the iPhone becomes a note in the share extension and goes
/// to iCloud from there; the app takes the note over without sending it again.
final class ShareInboxImportTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-share-import-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileStore.ensureDirectoryExists()
        try FileManager.default.createDirectory(at: ShareInboxImport.inboxDirectory(), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: base)
    }

    private var stateURL: URL { base.appendingPathComponent("sync/state.json") }

    /// What the extension's sheet leaves in the inbox: the file and its `.share.json`.
    private func dropInInbox(_ name: String, text: String, sharedAt: String) throws -> URL {
        let file = ShareInboxImport.inboxDirectory().appendingPathComponent(name)
        let sidecar = URL(fileURLWithPath: file.path + NoteShareSource.inboxSidecarSuffix)
        let provenance: [String: Any] = [
            NoteShareSource.InboxKey.fileName: name,
            NoteShareSource.InboxKey.sharedAt: sharedAt,
        ]
        try JSONSerialization.data(withJSONObject: provenance).write(to: sidecar)
        try Data(text.utf8).write(to: file)
        return file
    }

    func testNoteIsDatedWhenSharedNotWhenImported() async throws {
        let file = try dropInInbox("talk-3-46 PM.md", text: "# Разговор\nтекст", sharedAt: "2026-12-09T14:46:36Z")
        // The app got to the inbox eight minutes later.
        let later = ISO8601.parseEither("2026-12-09T14:54:14Z")!

        let outcome = try await ShareInboxImport.importFile(at: file, now: later)

        guard case .imported(let note) = outcome else { return XCTFail("not imported: \(outcome)") }
        let shared = ISO8601.parseEither("2026-12-09T14:46:36Z")!
        XCTAssertEqual(FileStore.recordingDateFromFileName(note), shared)
        let sidecar = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: note))
        let metadata = try XCTUnwrap(try JSONSerialization.jsonObject(with: sidecar) as? [String: Any])
        XCTAssertEqual(NoteAddedDate.read(metadata: metadata), shared)
        XCTAssertEqual(NoteShareSource(metadata: metadata)?.fileName, "talk-3-46 PM.md")
        XCTAssertEqual(NoteShareSource(metadata: metadata)?.sharedAt, shared)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "# Разговор\nтекст")
        let left = try FileManager.default.contentsOfDirectory(atPath: ShareInboxImport.inboxDirectory().path)
        XCTAssertEqual(left, [], "the file and its .share.json leave the inbox")
    }

    func testSecondImporterFindsTheFileTaken() async throws {
        let file = try dropInInbox("a.txt", text: "one", sharedAt: "2026-12-09T14:46:36Z")
        _ = try await ShareInboxImport.importFile(at: file)

        let again = try await ShareInboxImport.importFile(at: file)

        XCTAssertEqual(again, .taken)
        let notes = try FileManager.default.contentsOfDirectory(atPath: FileStore.recordingsDirectory().path)
            .filter { $0.hasSuffix(".txt") }
        XCTAssertEqual(notes.count, 1)
    }

    func testUnsupportedFileIsDropped() async throws {
        let file = try dropInInbox("thing.xyz", text: "?", sharedAt: "2026-12-09T14:46:36Z")

        let outcome = try await ShareInboxImport.importFile(at: file)

        XCTAssertEqual(outcome, .unsupported)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testUploadedShareIsAdoptedWithoutSecondUpload() async throws {
        let file = try dropInInbox("b.txt", text: "two", sharedAt: "2026-12-09T14:46:36Z")
        guard case .imported(let note) = try await ShareInboxImport.importFile(at: file) else { return XCTFail() }
        let transport = ShareFakeTransport()

        // The extension.
        let sent = await ShareUploadHandoff.upload(noteURL: note, transport: transport)
        XCTAssertTrue(sent)
        XCTAssertEqual(transport.uploaded.count, 1)

        // The app, later: its pass takes the note over and sends nothing again.
        let service = CloudRecordingSyncService(stateStore: SyncStateStore(stateURL: stateURL), transport: transport)
        try await service.syncNow()

        XCTAssertEqual(transport.uploaded.count, 1)
        let syncId = try XCTUnwrap(transport.uploaded.first)
        let entry = await SyncStateStore(stateURL: stateURL).entry(for: syncId)
        XCTAssertEqual(entry?.status, .uploaded)
        XCTAssertEqual(entry?.cloudChangeTag, "tag")
        XCTAssertEqual(ShareUploadHandoff.pending().count, 0)
    }

    func testFailedShareUploadIsSentByTheApp() async throws {
        let file = try dropInInbox("c.txt", text: "three", sharedAt: "2026-12-09T14:46:36Z")
        guard case .imported(let note) = try await ShareInboxImport.importFile(at: file) else { return XCTFail() }
        let transport = ShareFakeTransport()
        transport.offline = true

        let sent = await ShareUploadHandoff.upload(noteURL: note, transport: transport)
        XCTAssertFalse(sent)
        XCTAssertEqual(ShareUploadHandoff.pending().count, 1, "the handoff written before the upload stays")

        transport.offline = false
        let service = CloudRecordingSyncService(stateStore: SyncStateStore(stateURL: stateURL), transport: transport)
        try await service.syncNow()

        XCTAssertEqual(transport.uploaded.count, 1)
        XCTAssertEqual(ShareUploadHandoff.pending().count, 0)
    }
}

private final class ShareFakeTransport: CloudRecordingSyncTransport, @unchecked Sendable {
    struct Offline: Error {}
    var offline = false
    private(set) var uploaded: [SyncRecordingID] = []

    func upload(bundle: LocalRecordingBundle) async throws -> String? {
        if offline { throw Offline() }
        uploaded.append(bundle.manifest.syncId)
        return "tag"
    }

    func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary] {
        if offline { throw Offline() }
        return []
    }

    func fetchBundle(
        syncId: SyncRecordingID,
        skipping: @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool
    ) async throws -> RemoteRecordingBundle {
        throw RecordingSyncError.invalidCloudPayload("not in this fake")
    }

    func markDeleted(syncId: SyncRecordingID, updatedAt: Date) async throws {}
}
