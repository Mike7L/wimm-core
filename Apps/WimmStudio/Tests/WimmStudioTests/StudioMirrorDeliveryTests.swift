import Foundation
import XCTest
import WimmDomain
@testable import WimmStudio

/// Studio's mirror delivery with a stand-in pass: no rclone, no network.
/// The last test runs the real `wimm-worker mirror` against a local folder
/// when WIMM_TEST_WORKER and rclone are there.
@MainActor
final class StudioMirrorDeliveryTests: XCTestCase {
    private var library: URL!

    override func setUp() async throws {
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("wimm-mirror-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library.appendingPathComponent("Recordings"),
                                                withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: library)
    }

    private func writeHosts(_ json: String) throws {
        let dir = StudioMirrorDelivery.directory(library: library)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: dir.appendingPathComponent("hosts.json"))
    }

    private func report(ok: Bool = true, busy: Bool = false, fetched: Int = 0, delivered: Int = 0,
                        waiting: Int? = 0, refused: Int = 0, errors: [String] = []) -> MirrorReport {
        MirrorReport(ok: ok, busy: busy, fetched: fetched, delivered: delivered, waiting: waiting,
                     retained: (0..<refused).map { .init(file: "\($0).json", reason: "invalid") },
                     trashRequests: 0, errors: errors)
    }

    private func waitIdle(_ delivery: StudioMirrorDelivery) async throws {
        for _ in 0..<200 where delivery.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(delivery.isRunning)
    }

    func testWithoutHostsNothingRuns() async throws {
        let calls = Calls()
        let delivery = StudioMirrorDelivery(library: library, document: { nil },
                                            runner: { host, _, _ in calls.add(host.name); return .failure(MirrorError("x")) })
        delivery.deliver()
        try await waitIdle(delivery)
        XCTAssertEqual(calls.names, [])
        XCTAssertEqual(delivery.summary(), ["Зеркала не настроены (sync/mirror/hosts.json)"])
    }

    func testEachHostOncePerPassAndDocumentOnlyWhereAsked() async throws {
        try writeHosts("""
        {"hosts": [{"name": "a", "remote": "rclone:a:/W"}, {"name": "b", "remote": "b:/W", "sendsDocument": false}]}
        """)
        let calls = Calls()
        let document = URL(fileURLWithPath: "/tmp/doc.md")
        let delivery = StudioMirrorDelivery(library: library, document: { document }, runner: { host, _, doc in
            calls.add("\(host.name):\(doc?.lastPathComponent ?? "-")")
            return .success(MirrorReport(ok: true, busy: false, fetched: 2, delivered: 2, waiting: 0,
                                         retained: [], trashRequests: 0, errors: []))
        })
        delivery.deliver()
        try await waitIdle(delivery)
        XCTAssertEqual(calls.names, ["a:doc.md", "b:-"])
        XCTAssertEqual(delivery.statuses["a"]?.waiting, 0)
        // The status survives a restart.
        let reopened = StudioMirrorDelivery(library: library, document: { nil },
                                            runner: { _, _, _ in .failure(MirrorError("x")) })
        XCTAssertNotNil(reopened.statuses["b"]?.lastSuccess)
        XCTAssertTrue(reopened.summary().first?.hasPrefix("a: доставлено") == true)
    }

    func testOutageAlarmsOnceAfterFifteenMinutesAndClearsOnSuccess() throws {
        try writeHosts(#"{"hosts": [{"name": "sofia", "remote": "sofia:/W"}]}"#)
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let delivery = StudioMirrorDelivery(library: library, document: { nil },
                                            runner: { _, _, _ in .failure(MirrorError("x")) }, now: { clock })
        var alarms: [String] = []
        delivery.onAlarm = { alarms.append($0) }
        let host = MirrorHost(name: "sofia", remote: "sofia:/W")
        delivery.record(.success(report()), for: host)
        for minute in stride(from: 2, through: 30, by: 2) {
            clock = Date(timeIntervalSince1970: 1_000_000 + Double(minute * 60))
            delivery.record(.success(report(ok: false, waiting: nil, errors: ["забор Outbox: rclone copy"])), for: host)
        }
        XCTAssertEqual(alarms.count, 1)
        XCTAssertTrue(alarms[0].hasPrefix("Зеркало sofia: нет доставки"))
        XCTAssertTrue(delivery.summary()[0].contains("ошибка: забор Outbox"))
        // The queue count stays what the last readable pass saw.
        XCTAssertEqual(delivery.statuses["sofia"]?.waiting, 0)

        delivery.record(.success(report(fetched: 3, delivered: 3)), for: host)
        XCTAssertEqual(delivery.statuses["sofia"]?.failures, 0)
        XCTAssertNil(delivery.statuses["sofia"]?.failingSince)
        for minute in stride(from: 32, through: 60, by: 2) {
            clock = Date(timeIntervalSince1970: 1_000_000 + Double(minute * 60))
            delivery.record(.failure(MirrorError("нет wimm-worker в Studio")), for: host)
        }
        XCTAssertEqual(alarms.count, 2)
    }

    func testOneFailedPassIsNoAlarmAndBusyChangesNothing() throws {
        var clock = Date(timeIntervalSince1970: 2_000_000)
        let delivery = StudioMirrorDelivery(library: library, document: { nil },
                                            runner: { _, _, _ in .failure(MirrorError("x")) }, now: { clock })
        var alarms = 0
        delivery.onAlarm = { _ in alarms += 1 }
        let host = MirrorHost(name: "vic", remote: "vic:/W")
        delivery.record(.success(report(waiting: 4, refused: 1)), for: host)
        clock = clock.addingTimeInterval(3600)
        delivery.record(.success(report(ok: false, waiting: nil, errors: ["отправка зеркала: …"])), for: host)
        delivery.record(.success(report(busy: true)), for: host)
        XCTAssertEqual(alarms, 0)
        XCTAssertEqual(delivery.statuses["vic"]?.failures, 1)
        XCTAssertEqual(delivery.statuses["vic"]?.waiting, 4)
        XCTAssertEqual(delivery.statuses["vic"]?.refused, 1)
    }

    /// The real helper, a local folder as the mirror: one queued note arrives once.
    func testHelperDeliversAQueuedNote() async throws {
        guard ProcessInfo.processInfo.environment["WIMM_TEST_WORKER"] != nil else {
            throw XCTSkip("Set WIMM_TEST_WORKER to the built wimm-worker executable")
        }
        guard ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"].contains(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else { throw XCTSkip("rclone is not installed") }
        let mirror = library.appendingPathComponent("../\(library.lastPathComponent)-mirror").standardizedFileURL
        defer { try? FileManager.default.removeItem(at: mirror) }
        try FileManager.default.createDirectory(at: mirror.appendingPathComponent("Outbox"), withIntermediateDirectories: true)
        let id = "33333333-2222-4333-8444-555555555555"
        let message = #"{"version":1,"id":"\#(id)","createdAt":"2026-12-20T23:31:26+01:00","title":"MIRRORSWIFT","markdown":"MIRRORSWIFT\n","source":"cli"}"#
        try Data(message.utf8).write(to: mirror.appendingPathComponent("Outbox/\(id).json"))

        let host = MirrorHost(name: "local", remote: mirror.path)
        let result = await MirrorHelper.run(host: host, library: library, document: nil)
        let report = try result.get()
        XCTAssertTrue(report.ok, "\(report.errors)")
        XCTAssertEqual(report.delivered, 1)
        XCTAssertEqual(report.waiting, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mirror.appendingPathComponent("Sent/\(id).json").path))
        let notes = try FileManager.default.contentsOfDirectory(atPath: library.appendingPathComponent("Recordings").path)
            .filter { $0.hasSuffix(".md") }
        XCTAssertEqual(notes.count, 1)
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ name: String) { lock.withLock { list.append(name) } }
    var names: [String] { lock.withLock { list } }
}
