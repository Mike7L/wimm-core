import XCTest
import WimmDomain
import WimmInfrastructure
import WimmTranscription
@testable import WimmStudio

final class StudioTranscriptCatchUpTests: XCTestCase {
    private let audio = URL(fileURLWithPath: "/tmp/Wimm_2026-11-03_15-39-38_7F0604AC.m4a")

    // Which recordings need a run: TranscriptRuns.needsFileRun (NeedsFileRunTests in WimmCoreTests).

    func testDrainLeavesQueueToWorkerHoldingTheLock() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = RetranscriptionQueue(directory: dir)
        _ = try queue.enqueue([.init(file: audio.path, noteId: "n", model: ParakeetModel.ultra,
                                     analyze: false, reason: nil, requestedAt: Date())])
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // flock is per open file description, so a second open in this process conflicts too.
        let fd = open(queue.workerLockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer { flock(fd, LOCK_UN); close(fd) }

        let done = try await RetranscriptionWorker.drain(queue: queue, origin: "test", defaultReason: "test")
        XCTAssertNil(done)
        XCTAssertEqual(try queue.entries().map(\.state), [.queued])
    }

    func testDrainRecordsAMissingFileAsFailed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = RetranscriptionQueue(directory: dir)
        let missing = dir.appendingPathComponent("Wimm_2026-11-03_00-00-00_DEADBEEF.m4a")
        _ = try queue.enqueue([.init(file: missing.path, noteId: "n", model: ParakeetModel.ultra,
                                     analyze: false, reason: nil, requestedAt: Date())])

        let done = try await RetranscriptionWorker.drain(queue: queue, origin: "test", defaultReason: "test")
        XCTAssertEqual(done, 1)
        XCTAssertEqual(try queue.entries().map(\.state), [.failed])
        XCTAssertEqual(try queue.entries().first?.outcome, "recording file missing")
    }

    func testSyncedRecordingWithOnlyLiveTextNeedsARun() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let name = { (date: Date, id: String) -> URL in
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            return dir.appendingPathComponent("Wimm_\(f.string(from: date))_\(id).m4a")
        }
        let fresh = name(now.addingTimeInterval(-60), "AAAA0001")
        let old = name(now.addingTimeInterval(-30 * 86_400), "AAAA0002")
        for file in [fresh, old] {
            try Data([0]).write(to: file)
            let meta: [String: Any] = ["duration": 600.0, "transcription": "живой текст с iPhone"]
            try JSONSerialization.data(withJSONObject: meta)
                .write(to: FileStore.metadataURL(forRecordingURL: file))
        }
        let queue = RetranscriptionQueue(directory: dir.appendingPathComponent("queue"))

        XCTAssertEqual(StudioTranscriptCatchUp.needingRun([fresh, old], queue: queue, minimumAge: 0, now: now), [fresh])
        XCTAssertEqual(StudioTranscriptCatchUp.needingRun([fresh], queue: queue,
                                                          minimumAge: StudioTranscriptCatchUp.minimumAge, now: now), [])

        // With an unreadable queue nobody knows what ran before, so nothing is picked or written.
        let bad = Data("{".utf8), file = queue.directory.appendingPathComponent("retranscription-queue.json")
        try FileManager.default.createDirectory(at: queue.directory, withIntermediateDirectories: true)
        try bad.write(to: file)
        XCTAssertEqual(StudioTranscriptCatchUp.needingRun([fresh], queue: queue, minimumAge: 0, now: now), [])
        XCTAssertEqual(try Data(contentsOf: file), bad)
    }

    /// The launch sweep checks names first and reads the queue once; it must
    /// pick exactly the files the per-file check (queue lookup and sidecar for
    /// every listed file) picked.
    func testSweepPicksTheSameFilesAsThePerFileCheck() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        func base(_ ago: TimeInterval, _ id: String) -> String {
            "Wimm_\(formatter.string(from: now.addingTimeInterval(-ago)))_\(id)"
        }
        func write(_ name: String, sidecar: [String: Any]?) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try Data([0]).write(to: url)
            if let sidecar {
                try JSONSerialization.data(withJSONObject: sidecar)
                    .write(to: FileStore.metadataURL(forRecordingURL: url))
            }
            return url
        }
        let live: [String: Any] = ["duration": 60.0, "transcription": ["localTranscript": "живой текст"]]
        let ran: [String: Any] = ["duration": 60.0, "transcription": ["transcript": "текст",
                                                                       "provider": "parakeet", "model": "parakeet:ultra"]]
        _ = try write(base(3600, "B0000001") + ".m4a", sidecar: live)        // needs a run
        _ = try write(base(3600, "B0000002") + ".m4a", sidecar: nil)         // no sidecar: needs a run
        _ = try write(base(3600, "B0000003") + ".m4a", sidecar: ran)         // already ran
        _ = try write(base(3600, "B0000004") + ".m4a", sidecar: ["duration": 0.5])  // too short
        _ = try write(base(3600, "B0000005") + ".m4a", sidecar: ["transcription": ["speechStatus": "no_speech"]])
        _ = try write(base(3600, "B0000006") + "_micro.m4a", sidecar: nil)   // derived copy
        _ = try write(base(3600, "B0000007") + "_mini.m4a", sidecar: nil)    // legacy derived copy
        _ = try write(base(3600, "B0000008") + ".heic", sidecar: [:])        // not audio
        _ = try write(base(3600, "B0000009") + ".txt", sidecar: [:])         // not audio
        _ = try write(base(30 * 86_400, "B0000010") + ".m4a", sidecar: live) // outside the window
        _ = try write(base(60, "B0000011") + ".m4a", sidecar: live)          // too fresh at launch
        let queuedName = try write(base(3600, "B0000012") + ".m4a", sidecar: live).lastPathComponent
        let activeName = try write(base(3600, "B0000013") + ".M4A", sidecar: live).lastPathComponent
        _ = try write("no-date.m4a", sidecar: live)

        let listed = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [], options: [.skipsHiddenFiles])
        // The listing may spell the temp folder as /private/var/…: the queue
        // entry and the active file use the listed form, as Studio's own do.
        let queued = try XCTUnwrap(listed.first { $0.lastPathComponent == queuedName })
        let active = try XCTUnwrap(listed.first { $0.lastPathComponent == activeName })
        let queue = RetranscriptionQueue(directory: dir.appendingPathComponent("queue"))
        _ = try queue.enqueue([.init(file: queued.path, noteId: "q", model: ParakeetModel.ultra,
                                     analyze: false, reason: nil, requestedAt: now)])

        for minimumAge in [0, StudioTranscriptCatchUp.minimumAge] {
            let cutoff = now.addingTimeInterval(-Double(StudioTranscriptCatchUp.sweepDays) * 86_400)
            let perFile = try listed.filter { $0.standardizedFileURL != active.standardizedFileURL }.filter { file in
                guard let date = FileStore.recordingDateFromFileName(file),
                      date >= cutoff, now.timeIntervalSince(date) >= minimumAge,
                      try queue.latest(forFile: file.path) == nil else { return false }
                return TranscriptRuns.needsFileRun(file: file, sidecar: StudioTranscriptCatchUp.sidecar(of: file))
            }
            let swept = StudioTranscriptCatchUp.needingRun(listed, excluding: active, queue: queue,
                                                           minimumAge: minimumAge, now: now)
            XCTAssertEqual(Set(swept), Set(perFile), "minimumAge \(minimumAge)")
            XCTAssertEqual(swept, perFile, "order kept")
        }
        let names = StudioTranscriptCatchUp.needingRun(listed, excluding: active, queue: queue,
                                                       minimumAge: StudioTranscriptCatchUp.minimumAge, now: now)
            .map { $0.lastPathComponent }.sorted()
        XCTAssertEqual(names, [base(3600, "B0000001") + ".m4a", base(3600, "B0000002") + ".m4a"])
    }
}
