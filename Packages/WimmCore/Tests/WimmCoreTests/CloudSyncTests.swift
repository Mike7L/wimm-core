import CloudKit
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// The engine as the apps run it: passes, the talk with iCloud and the real core, on two invented libraries.
/// What is merged, installed and kept has its tests in Rust (`Rust/crates/wimm-core/src/sync`).
final class CloudSyncTests: XCTestCase {
    private var root: URL!
    private let cloud = InventedCloud()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wimm-sync-" + UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private struct Device {
        let service: CloudRecordingSyncService
        let core: RustCore
        let notes: URL

        func write(_ text: String, _ name: String) throws -> URL {
            let file = notes.appendingPathComponent(name)
            try Data(text.utf8).write(to: file)
            return file
        }

        func text(_ name: String) -> String? {
            try? String(contentsOf: notes.appendingPathComponent(name), encoding: .utf8)
        }
    }

    private func device(_ name: String) throws -> Device {
        let base = root.appendingPathComponent(name)
        let notes = base.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let core = try XCTUnwrap(RustCore(builtCoreFunctions(), base: base))
        return Device(service: CloudRecordingSyncService(core: core, cloud: cloud), core: core, notes: notes)
    }

    private let noteName = "Wimm_2026-12-06_15-30-00_A1B2C3D4.md"

    // MARK: - Two devices

    func testANoteAndItsEditsTravelBothWays() async throws {
        let mac = try device("mac"), phone = try device("phone")
        try await mac.service.enqueueNewRecording(mac.write("Купить хлеб", noteName))
        try await mac.service.uploadPending()
        let arrived = try await phone.service.syncNow()
        XCTAssertTrue(arrived)
        XCTAssertEqual(phone.text(noteName), "Купить хлеб")
        let downloaded = await phone.service.drainFreshlyDownloaded()
        XCTAssertEqual(downloaded.map(\.lastPathComponent), [noteName])
        let left = await phone.service.drainFreshlyDownloaded()
        XCTAssertEqual(left, [])

        let edited = try phone.write("Купить хлеб и молоко", noteName)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(20)], ofItemAtPath: edited.path)
        _ = try await phone.service.syncNow()
        _ = try await mac.service.syncNow()
        XCTAssertEqual(mac.text(noteName), "Купить хлеб и молоко")
        let again = try await mac.service.syncNow()
        XCTAssertFalse(again, "nothing new")
    }

    func testAVersionSavedMeanwhileIsTakenInBeforeTheUpload() async throws {
        let mac = try device("mac"), phone = try device("phone")
        try await mac.service.enqueueNewRecording(mac.write("Один", noteName))
        try await mac.service.uploadPending()
        _ = try await phone.service.syncNow()
        for (device, text, later) in [(mac, "Один с Mac", 20.0), (phone, "Один с iPhone", 40.0)] {
            let file = try device.write(text, noteName)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(later)], ofItemAtPath: file.path)
            try await device.service.enqueueNewRecording(file)
        }
        try await mac.service.uploadPending()
        try await phone.service.uploadPending()
        _ = try await mac.service.syncNow()
        XCTAssertEqual(mac.text(noteName), phone.text(noteName))
        let history = try String(contentsOf: phone.notes.deletingLastPathComponent()
            .appendingPathComponent("NoteHistory/\(noteName).json"), encoding: .utf8)
        XCTAssertTrue(history.contains("Один с Mac"), "the text that lost stays readable")
    }

    func testADeletionReachesTheOtherDeviceAndARestoreTakesItBack() async throws {
        let mac = try device("mac"), phone = try device("phone")
        try await mac.service.enqueueNewRecording(mac.write("Старая", noteName))
        try await mac.service.uploadPending()
        _ = try await phone.service.syncNow()

        struct Move: RustCoreRequest { let op: String; let file: String; let in_cloud = true }
        struct Moved: Decodable { let file: String?; let id: String?; let cloud: NoteTrash.CloudOutcome? }
        let moved: Moved = try mac.core.call(Move(op: "trash_move", file: noteName))
        XCTAssertEqual(moved.cloud, .queued)
        let isSent = await mac.service.sendDeleteNow(try XCTUnwrap(moved.id))
        XCTAssertTrue(isSent)
        _ = try await phone.service.syncNow()
        XCTAssertNil(phone.text(noteName))
        XCTAssertTrue(FileManager.default.fileExists(atPath: phone.notes.deletingLastPathComponent().appendingPathComponent("Trash/\(noteName)").path))

        let _: Moved = try mac.core.call(Move(op: "trash_restore", file: try XCTUnwrap(moved.file)))
        try await mac.service.uploadPending()
        _ = try await phone.service.syncNow()
        XCTAssertEqual(phone.text(noteName), "Старая")
    }

    // MARK: - Recording in progress

    func testANoteBeingRecordedGoesUpWhenItIsFinished() async throws {
        let phone = try device("phone")
        let live = try phone.write("Растёт", noteName)
        CaptureInProgress.insert(live)
        defer { CaptureInProgress.remove(live) }
        try await phone.service.enqueueNewRecording(live)
        try await phone.service.enqueueNewRecording(phone.write("Готова", "Wimm_2026-12-06_15-00-00_B1B2C3D4.md"))
        try await phone.service.uploadPending()
        XCTAssertEqual(cloud.saves, 1, "the rest of the queue still goes up")
        CaptureInProgress.remove(live)
        try await phone.service.uploadPending()
        XCTAssertEqual(cloud.saves, 2)
    }

    // MARK: - One pass at a time

    func testOverlappingUploadsSendEachNoteOnce() async throws {
        let mac = try device("mac")
        for index in 0..<3 {
            try await mac.service.enqueueNewRecording(mac.write("\(index)", "Wimm_2026-12-06_20-3\(index)-00_A1B2C3D\(index).md"))
        }
        cloud.delay = 20_000_000
        async let first: Void = mac.service.uploadPending()
        async let second: Void = mac.service.uploadPending()
        async let third: Void = mac.service.uploadPending()
        _ = try await (first, second, third)
        XCTAssertEqual(cloud.saves, 3)
        XCTAssertEqual(cloud.mostAtOnce, 1)
    }

    func testOverlappingPassesFollowEachOther() async throws {
        let mac = try device("mac")
        _ = try await mac.service.syncNow()
        cloud.asked = []
        cloud.delay = 50_000_000
        let first = Task { try await mac.service.syncNow() }
        try await Task.sleep(nanoseconds: 10_000_000)
        async let second = mac.service.syncNow()
        async let third = mac.service.syncNow(fullScan: true)
        _ = try await (first.value, second, third)
        XCTAssertEqual(cloud.mostAtOnce, 1)
        // The first caller's pass, then one for both that came meanwhile, doing what all of them asked.
        XCTAssertEqual(cloud.asked.map { $0 == nil }, [false, true])
    }

    func testMergedRequestDoesWhatEveryCallerAsked() {
        typealias Request = CloudRecordingSyncService.SyncRequest
        let quick = Request(fullScan: false, recentOnly: true)
        let normal = Request(fullScan: false, recentOnly: false)
        let full = Request(fullScan: true, recentOnly: false)
        XCTAssertEqual(quick.merged(with: quick), quick)
        XCTAssertEqual(quick.merged(with: normal), normal)
        XCTAssertEqual(normal.merged(with: full), full)
        XCTAssertEqual(quick.merged(with: full), full)
    }

    // MARK: - An extension's own upload

    private struct Left: Decodable { let is_sent: Bool }
    private struct Leave: RustCoreRequest {
        let op = "share_leave"
        let file: String
    }

    private func isSent(_ note: URL, _ core: RustCore) throws -> Bool {
        try (core.sync(Leave(file: note.lastPathComponent)) as Left).is_sent
    }

    /// A note as an extension leaves it, with its id.
    private func saved(_ text: String, on phone: Device) throws -> URL {
        let note = try phone.write(text, noteName)
        try putSidecar(["recordingId": UUID().uuidString], for: note)
        return note
    }

    func testAnExtensionsUploadIsTakenOverAndNotSentAgain() async throws {
        let phone = try device("phone"), mac = try device("mac")
        let note = try saved("Сверь расписание парома", on: phone)
        let first = await ShareUploadHandoff.upload(note, core: phone.core, cloud: cloud, from: "relay", within: 5)
        XCTAssertTrue(first)
        // The assistant lost the reply and asks again.
        let second = await ShareUploadHandoff.upload(note, core: phone.core, cloud: cloud, from: "relay", within: 5)
        XCTAssertTrue(second)
        _ = try await phone.service.syncNow(recentOnly: true)
        XCTAssertEqual(cloud.saves, 1)
        _ = try await mac.service.syncNow()
        XCTAssertEqual(mac.text(noteName), "Сверь расписание парома")
    }

    func testAnExtensionGivesUpInTimeAndStillNotesWhatCameLater() async throws {
        let phone = try device("phone")
        let note = try saved("Долго", on: phone)
        cloud.delay = 200_000_000
        let sent = await ShareUploadHandoff.upload(note, core: phone.core, cloud: cloud, from: "relay", within: 0.05)
        XCTAssertFalse(sent)
        for _ in 0..<100 where try !isSent(note, phone.core) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(try isSent(note, phone.core))
    }

    func testWhatAnExtensionCouldNotSendGoesWithTheApp() async throws {
        let phone = try device("phone")
        let note = try saved("Без сети", on: phone)
        cloud.error = CKError(.networkUnavailable)
        let sent = await ShareUploadHandoff.upload(note, core: phone.core, cloud: cloud)
        XCTAssertFalse(sent)
        cloud.error = nil
        _ = try await phone.service.syncNow(recentOnly: true)
        XCTAssertEqual(cloud.saves, 1)
    }

    func testAnExtensionSendsNothingInPrivateMode() async throws {
        let phone = try device("phone")
        let note = try saved("Личное", on: phone)
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        defer { unsetenv("WIMM_PRIVATE_MODE") }
        let sent = await ShareUploadHandoff.upload(note, core: phone.core, cloud: cloud)
        XCTAssertFalse(sent)
        XCTAssertEqual(cloud.requests, 0)
    }

    // MARK: - What CloudKit answers

    func testNothingIsSentBeforeTheTimeCloudKitAskedFor() async throws {
        let mac = try device("mac")
        try await mac.service.enqueueNewRecording(mac.write("Ждёт", noteName))
        cloud.error = CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: NSNumber(value: 60.0)])
        try await mac.service.uploadPending()
        cloud.error = nil
        let asked = cloud.requests
        try await mac.service.uploadPending()
        XCTAssertEqual(cloud.requests, asked)
    }

    func testAPassStoppedByTheNetworkWaitsForIt() async throws {
        let mac = try device("mac")
        try await mac.service.enqueueNewRecording(mac.write("Ждёт", noteName))
        cloud.error = CKError(.networkUnavailable)
        do {
            _ = try await mac.service.syncNow()
            XCTFail("offline")
        } catch {}
        let waits = await mac.service.isAwaitingNetwork()
        XCTAssertTrue(waits)
        cloud.error = nil
        _ = try await mac.service.syncNow()
        let stillWaits = await mac.service.isAwaitingNetwork()
        XCTAssertFalse(stillWaits)
        XCTAssertEqual(cloud.saves, 1)
    }

    /// `Rust/crates/wimm-core/src/sync.rs`, `code`.
    func testTheCoreKnowsCloudKitsErrorCodes() {
        let codes: [CKError.Code] = [.networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy, .quotaExceeded]
        XCTAssertEqual(codes.map(\.rawValue), [3, 4, 6, 7, 23, 25])
        let asked = SyncCloudError(CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: NSNumber(value: 3.0)]))
        XCTAssertEqual(asked.code, 7)
        XCTAssertEqual(asked.retry_after, 3)
        XCTAssertNil(SyncCloudError(SyncError.noRecord).code)
    }

    func testAPlanBecomesARecordAndARecordItsHead() throws {
        let plan = try JSONDecoder().decode(SyncPlan.self, from: Data(#"""
        {"fields":{"texts":{"syncId":"n1","manifestJSON":"{}","asset0RelativePath":"Recordings/a.md"},
        "numbers":{"isDeleted":0,"assetCount":1},"times":{"updatedAt":1765000000000}},
        "assets":[{"key":"asset0","path":"/tmp/a.md"}],"receipt":"r","log":[]}
        """#.utf8))
        let record = CKRecord(recordType: "RecordingBundle", recordID: .init(recordName: "n1"))
        CloudKitSyncCloud.fill(record, with: plan)
        XCTAssertEqual((record["asset0"] as? CKAsset)?.fileURL?.path, "/tmp/a.md")
        let head = CloudKitSyncCloud.head(record)
        XCTAssertEqual(head.summary, SyncSummary(id: "n1", updatedAt: Date(timeIntervalSince1970: 1_765_000_000), isDeleted: false, tag: nil))
        XCTAssertEqual(head.assets, ["Recordings/a.md"])
        XCTAssertEqual(head.manifest, "{}")
    }
}

/// iCloud's private database in memory: a save needs the tag of the version that it replaces.
final class InventedCloud: SyncCloud, @unchecked Sendable {
    private struct Record {
        var tag: String
        var texts: [String: String] = [:]
        var numbers: [String: Int64] = [:]
        var times: [String: Int64] = [:]
        var files: [String: URL] = [:]
    }

    private let lock = NSLock()
    private var records: [String: Record] = [:]
    private var running = 0
    private(set) var mostAtOnce = 0
    private(set) var requests = 0
    private(set) var saves = 0
    var asked: [Date?] = []
    var delay: UInt64 = 0
    var error: Error?
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wimm-cloud-" + UUID().uuidString)

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func answer<T>(_ act: () throws -> T) async throws -> T {
        lock.withLock {
            requests += 1
            running += 1
            mostAtOnce = max(mostAtOnce, running)
        }
        defer { lock.withLock { running -= 1 } }
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        if let error { throw error }
        return try lock.withLock(act)
    }

    private func summary(_ id: String, _ record: Record) -> SyncSummary {
        SyncSummary(id: id, updatedAt: Date(timeIntervalSince1970: Double(record.times["updatedAt"] ?? 0) / 1000),
                    isDeleted: record.numbers["isDeleted"] == 1, tag: record.tag)
    }

    func head(of id: String) async throws -> SyncHead? {
        try await answer {
            records[id].map { record in
                SyncHead(summary: summary(id, record), manifest: record.texts["manifestJSON"],
                         assets: (0..<Int(record.numbers["assetCount"] ?? 0)).map { record.texts["asset\($0)RelativePath"] })
            }
        }
    }

    func save(_ plan: SyncPlan, as id: String, over head: SyncHead?) async throws -> SyncSaved? {
        try await answer {
            guard records[id]?.tag == head?.summary.tag else { return nil }
            saves += 1
            var record = records[id] ?? Record(tag: "")
            record.tag = "tag\(saves)"
            record.texts.merge(plan.fields.texts) { $1 }
            record.numbers.merge(plan.fields.numbers) { $1 }
            record.times.merge(plan.fields.times) { $1 }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for asset in plan.assets {
                let copy = folder.appendingPathComponent(UUID().uuidString)
                try FileManager.default.copyItem(at: URL(fileURLWithPath: asset.path), to: copy)
                record.files[asset.key] = copy
            }
            records[id] = record
            return SyncSaved(tag: record.tag)
        }
    }

    func changes(since: Date?) async throws -> [SyncSummary] {
        try await answer {
            asked.append(since)
            return records.map { summary($0.key, $0.value) }.filter { $0.updated_at > (since?.syncMillis ?? .min) }
        }
    }

    func assets(_ indexes: [Int], of id: String) async throws -> SyncAssets {
        try await answer {
            guard let record = records[id] else { return SyncAssets(files: [], tag: nil) }
            let files = indexes.compactMap { index in
                record.files["asset\(index)"].map {
                    SyncAsset(index: index, path: $0.path, role: record.texts["asset\(index)Role"],
                              name: record.texts["asset\(index)Name"], relative: record.texts["asset\(index)RelativePath"])
                }
            }
            return SyncAssets(files: files, tag: record.tag)
        }
    }

    func subscribe() async throws {}
}
