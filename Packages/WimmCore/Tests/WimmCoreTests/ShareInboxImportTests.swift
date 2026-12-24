import ImageIO
import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// A file shared on the iPhone becomes a note in the share extension and goes
/// to iCloud from there; the app takes the note over without sending it again.
/// How the note is dated, named and described is tested in `share_import.rs`.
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

    private func core() throws -> RustCore {
        try XCTUnwrap(RustCore(builtCoreFunctions(), base: StoragePaths.baseDirectory()))
    }

    private var stateURL: URL { base.appendingPathComponent("sync/state.json") }

    /// What the extension's sheet leaves in the inbox: the file and its `.share.json`.
    private func dropInInbox(_ name: String, text: String, sharedAt: String) throws -> URL {
        let file = ShareInboxImport.inboxDirectory().appendingPathComponent(name)
        let sidecar = URL(fileURLWithPath: file.path + NoteShareSource.inboxSidecarSuffix)
        let provenance: [String: Any] = [
            "fileName": name,
            "sharedAt": sharedAt,
        ]
        try JSONSerialization.data(withJSONObject: provenance).write(to: sidecar)
        try Data(text.utf8).write(to: file)
        return file
    }

    func testNoteIsDatedWhenSharedNotWhenImported() async throws {
        let file = try dropInInbox("talk-3-46 PM.md", text: "# Разговор\nтекст", sharedAt: "2026-12-09T14:46:36Z")
        // The app got to the inbox eight minutes later.
        let later = ISO8601.parseEither("2026-12-09T14:54:14Z")!

        let outcome = try await ShareInboxImport.importFile(at: file, into: core(), now: later)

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
        _ = try await ShareInboxImport.importFile(at: file, into: core())

        let again = try await ShareInboxImport.importFile(at: file, into: core())

        XCTAssertEqual(again, .taken)
        let notes = try FileManager.default.contentsOfDirectory(atPath: FileStore.recordingsDirectory().path)
            .filter { $0.hasSuffix(".txt") }
        XCTAssertEqual(notes.count, 1)
    }

    func testUnsupportedFileIsDropped() async throws {
        let file = try dropInInbox("thing.xyz", text: "?", sharedAt: "2026-12-09T14:46:36Z")

        let outcome = try await ShareInboxImport.importFile(at: file, into: core())

        XCTAssertEqual(outcome, .unsupported)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// What only Apple's frameworks read from a photo: Swift passes it on.
    func testPhotoCarriesItsShootingTimePlaceAndCamera() async throws {
        let file = ShareInboxImport.inboxDirectory().appendingPathComponent("IMG_1.jpg")
        let pixel = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let photo = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(photo, pixel, [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:07:01 12:00:00", kCGImagePropertyExifOffsetTimeOriginal: "+02:00",
            ],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Invented Camera"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 33.5, kCGImagePropertyGPSLatitudeRef: "S",
                kCGImagePropertyGPSLongitude: 18.25, kCGImagePropertyGPSLongitudeRef: "E",
            ],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(photo))

        let outcome = try await ShareInboxImport.importFile(at: file, into: core())

        guard case .imported(let note) = outcome else { return XCTFail("not imported: \(outcome)") }
        let shot = ISO8601.parseEither("2026-07-01T10:00:00Z")
        XCTAssertEqual(FileStore.recordingDateFromFileName(note), shot)
        let sidecar = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: note))
        let metadata = try XCTUnwrap(try JSONSerialization.jsonObject(with: sidecar) as? [String: Any])
        XCTAssertEqual(NoteLocation(sidecarValue: metadata[NoteLocation.metadataKey]),
                       NoteLocation(latitude: -33.5, longitude: 18.25, source: .media))
        XCTAssertEqual(NoteShareSource(metadata: metadata), NoteShareSource(app: "Invented Camera", date: shot, dateBasis: .embedded))
        XCTAssertEqual(metadata[NoteOrigin.metadataKey] as? [String: String], NoteOrigin.metadataValue)
        let recording = try RecordingMetadata.load(for: note)
        XCTAssertTrue(recording.isComplete)
        XCTAssertEqual(recording.recordingURL.lastPathComponent, note.lastPathComponent)
    }

    func testUploadedShareIsAdoptedWithoutSecondUpload() async throws {
        let file = try dropInInbox("b.txt", text: "two", sharedAt: "2026-12-09T14:46:36Z")
        guard case .imported(let note) = try await ShareInboxImport.importFile(at: file, into: core()) else { return XCTFail() }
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
        guard case .imported(let note) = try await ShareInboxImport.importFile(at: file, into: core()) else { return XCTFail() }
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
