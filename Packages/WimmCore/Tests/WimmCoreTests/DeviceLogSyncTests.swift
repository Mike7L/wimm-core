import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// The iPhone's logs reach the Mac over an invented iCloud. Which of them and when is tested in
/// `Rust/crates/wimm-core/src/device_logs.rs`.
final class DeviceLogSyncTests: XCTestCase {
    private var root: URL!
    private let cloud = InventedLogCloud()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wimm-logs-" + UUID().uuidString)
    }

    override func tearDown() {
        unsetenv("WIMM_PRIVATE_MODE")
        try? FileManager.default.removeItem(at: root)
    }

    private func sync(_ device: String, _ role: DeviceLogSync.Role) throws -> DeviceLogSync {
        DeviceLogSync(core: try XCTUnwrap(RustCore(builtCoreFunctions(), base: root.appendingPathComponent(device))), cloud: cloud, role: role)
    }

    private var today: String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        return "events_\(format.string(from: Date())).jsonl"
    }

    private func write(_ text: String) throws {
        let events = root.appendingPathComponent("phone/logs/events")
        try FileManager.default.createDirectory(at: events, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: events.appendingPathComponent(today))
    }

    private func collected() throws -> [String] {
        let devices = root.appendingPathComponent("mac/logs/devices")
        return try FileManager.default.contentsOfDirectory(at: devices, includingPropertiesForKeys: nil).map {
            try String(contentsOf: $0.appendingPathComponent(today), encoding: .utf8)
        }
    }

    func testTheMacGetsWhatThePhoneWrote() async throws {
        let phone = try sync("phone", .uploader), mac = try sync("mac", .collector)
        let text = String(repeating: "{\"event\":\"recording.saved\"}\n", count: 200)
        try write(text)
        await phone.syncNow()
        await mac.syncNow()
        XCTAssertEqual(try collected(), [text])
        XCTAssertEqual(cloud.downloads, 1)
        await mac.syncNow(force: true)
        XCTAssertEqual(cloud.downloads, 1, "a copy that is the same is not fetched again")

        try write(text + "{}\n")
        await phone.syncNow()
        await mac.syncNow(force: true)
        XCTAssertEqual(try collected(), [text], "half an hour has not passed")
        await phone.syncNow(force: true)
        await mac.syncNow(force: true)
        XCTAssertEqual(try collected(), [text + "{}\n"])
    }

    /// Two devices put themselves into the list of devices at the same time.
    func testTheListOfDevicesIsMadeAgainWhenItChangedMeanwhile() async throws {
        try write("{}\n")
        cloud.refusals = 1
        await (try sync("phone", .uploader)).syncNow()
        XCTAssertEqual(cloud.changes, 2)
        await (try sync("mac", .collector)).syncNow()
        XCTAssertEqual(try collected(), ["{}\n"])
    }

    func testPrivateModeSendsNothing() async throws {
        try write("{}\n")
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        await (try sync("phone", .uploader)).syncNow(force: true)
        XCTAssertEqual(cloud.saves, 0)
    }
}

private final class InventedLogCloud: DeviceLogCloud, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: (manifest: String?, file: URL?)] = [:]
    private(set) var saves = 0
    private(set) var changes = 0
    private(set) var downloads = 0
    /// How many changes come too late.
    var refusals = 0
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wimm-log-cloud-" + UUID().uuidString)

    deinit { try? FileManager.default.removeItem(at: folder) }

    func manifest(of record: String) async throws -> String? {
        lock.withLock { records[record].map { $0.manifest ?? "" } }
    }

    private func put(_ record: DeviceLogRecord) throws {
        var file = records[record.record]?.file
        if let asset = record.assets?.first {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: asset.path), to: copy)
            file = copy
        }
        records[record.record] = (record.fields?.texts["manifestJSON"], file)
        saves += 1
    }

    func save(_ record: DeviceLogRecord) async throws {
        try lock.withLock { try put(record) }
    }

    func delete(_ names: [String]) async throws {
        lock.withLock { for name in names { records[name] = nil } }
    }

    func change(_ record: String, _ make: @Sendable (String?) throws -> DeviceLogRecord?) async throws -> Bool {
        try lock.withLock {
            changes += 1
            let made = try make(records[record]?.manifest)
            if refusals > 0 {
                refusals -= 1
                return false
            }
            if let made { try put(made) }
            return true
        }
    }

    func asset(of record: String) async throws -> SyncAsset? {
        lock.withLock {
            guard let file = records[record]?.file else { return nil }
            downloads += 1
            return SyncAsset(index: 0, path: file.path, role: nil, name: nil, relative: nil)
        }
    }
}
