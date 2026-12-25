import XCTest
@preconcurrency import AVFoundation
@testable import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// The start of a commanded recording: what is kept, in which order things reach the
/// disk, and the timing lines the event log gets.
@MainActor
final class CaptureStartTests: XCTestCase {
    private func waitUntil(_ predicate: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    /// Identity sidecars in the library: the ones a start writes before its audio file.
    private func identitySidecars() -> Set<String> {
        let folder = FileStore.recordingsDirectory()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.filter { name in
            guard name.hasSuffix(".meta.json"),
                  let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let sidecar = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return sidecar[RecordingIdentity.metadataKey] != nil
        })
    }

    private func remove(_ note: URL?) {
        guard let note else { return }
        try? FileManager.default.removeItem(at: note)
        try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: note))
    }

    /// The engine runs before the note's file exists. What it hears in between used to
    /// reach only the live text; it is the beginning of the note's audio.
    func testSoundHeardBeforeTheFileIsAttachedOpensTheNote() async throws {
        let mic = StartTestMicrophone(secondsDuringStart: 1.0)
        let live = StartTestASR(texts: [])
        let capture = CaptureSession(sourceFactory: { mic }, liveFactory: { live })
        capture.allowsNoteCardAnalysis = false
        defer { capture.finishForTermination() }

        let before = Date()
        await capture.start()
        XCTAssertEqual(capture.phase, .recording)
        let note = try XCTUnwrap(capture.recordingURL)
        defer { remove(note) }

        let timing = try XCTUnwrap(capture.lastStartTiming)
        XCTAssertEqual(timing.preRollMs, 1000)
        let startedAt = try XCTUnwrap(capture.startedAt)
        XCTAssertLessThan(startedAt, before.addingTimeInterval(-0.5), "the note begins when the engine did")
        await waitUntil { await live.appended >= 12_000 }

        await capture.stop()
        XCTAssertEqual(capture.phase, .idle)
        let written = try AVAudioFile(forReading: note)
        XCTAssertGreaterThan(Double(written.length) / written.fileFormat.sampleRate, 0.7,
                             "the sound from before the file was attached is missing from the note")
    }

    func testAStartWithoutEarlySoundBeginsAtTheFile() async throws {
        let capture = CaptureSession(sourceFactory: { StartTestMicrophone() },
                                     liveFactory: { StartTestASR(texts: []) })
        capture.allowsNoteCardAnalysis = false
        defer { capture.finishForTermination() }

        await capture.start()
        let note = try XCTUnwrap(capture.recordingURL)
        defer { remove(note) }
        let timing = try XCTUnwrap(capture.lastStartTiming)
        XCTAssertEqual(timing.preRollMs, 0)
        XCTAssertGreaterThanOrEqual(timing.micRequestMs, 0)
        XCTAssertGreaterThanOrEqual(timing.engineMs, timing.micRequestMs)
        XCTAssertGreaterThanOrEqual(timing.fileMs, timing.engineMs)
        XCTAssertGreaterThanOrEqual(timing.sidecarMs, 0)
        XCTAssertLessThanOrEqual(timing.sidecarMs, timing.fileMs, "the sidecar is on disk before the file is attached")
        XCTAssertEqual(timing.transport, "unknown")
        await capture.stop()
    }

    /// The identity sidecar is written beside the microphone start now, not before it;
    /// it must still be on disk before the audio file is created.
    func testTheIdentitySidecarIsWrittenBeforeTheAudioFile() async throws {
        _ = try openTestLibrary()
        let seen = SidecarWrites()
        let observer = NotificationCenter.default.addObserver(
            forName: FileStore.sidecarDidChange, object: nil, queue: nil
        ) { event in
            guard let sidecar = event.object as? URL else { return }
            let folder = sidecar.deletingLastPathComponent()
            let audio = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasSuffix("." + AudioFileSink.fileExtension) }
            seen.record(sidecar: sidecar.lastPathComponent, audioPresent: audio)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // A slow microphone start gives the sidecar write all the time it needs.
        let capture = CaptureSession(sourceFactory: { StartTestMicrophone(startDelay: 0.1) },
                                     liveFactory: { StartTestASR(texts: []) })
        capture.allowsNoteCardAnalysis = false
        defer { capture.finishForTermination() }

        await capture.start()
        let note = try XCTUnwrap(capture.recordingURL)
        defer { remove(note) }
        let sidecarName = FileStore.metadataURL(forRecordingURL: note).lastPathComponent
        let first = try XCTUnwrap(seen.first(for: sidecarName), "the start wrote no identity sidecar")
        XCTAssertFalse(first.contains(note.lastPathComponent), "the audio file existed before its sidecar")
        let sidecar = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: FileStore.metadataURL(forRecordingURL: note))) as? [String: Any])
        XCTAssertNotNil(sidecar[RecordingIdentity.metadataKey], "the note has its recordingId from the start")
        await capture.stop()
    }

    /// A start that fails while the sidecar is still being written leaves nothing behind.
    func testAFailedStartLeavesNoSidecar() async throws {
        _ = try openTestLibrary()
        let before = identitySidecars()
        for _ in 0..<5 {
            let capture = CaptureSession(sourceFactory: { StartTestMicrophone(refusesAccess: true) },
                                         liveFactory: { StartTestASR(texts: []) })
            capture.allowsNoteCardAnalysis = false
            await capture.start()
            XCTAssertEqual(capture.phase, .idle)
            XCTAssertNil(capture.recordingURL)
            XCTAssertNotNil(capture.errorMessage)
            XCTAssertNil(capture.lastStartTiming, "a failed start writes no timing line")
        }
        XCTAssertEqual(identitySidecars(), before, "a refused microphone left a note's sidecar in the library")
    }

    func testTimingLinesKeepTheirFormat() {
        var timing = CaptureStartTiming()
        XCTAssertEqual(timing.logLine,
                       "[Capture] start timing mic_request_ms=-1 engine_ms=-1 file_ms=-1 sidecar_ms=-1 preroll_ms=0 transport=unknown")
        timing.micRequestMs = 3
        timing.engineMs = 540
        timing.fileMs = 548
        timing.sidecarMs = 9
        timing.preRollMs = 21
        timing.transport = "builtIn"
        XCTAssertEqual(timing.logLine,
                       "[Capture] start timing mic_request_ms=3 engine_ms=540 file_ms=548 sidecar_ms=9 preroll_ms=21 transport=builtIn")
        XCTAssertEqual(CaptureSession.firstLiveTextLine(ms: 760, readyMs: 140, origin: "command"),
                       "[Capture] first live text ms=760 ready_ms=140 origin=command")
        XCTAssertEqual(CaptureSession.milliseconds(.milliseconds(1_250)), 1_250)
        XCTAssertEqual(CaptureSession.milliseconds(.seconds(2)), 2_000)
    }

    /// The reader used to look once at the start, find nothing, and sleep a second.
    /// Before the first words it now looks again after a quarter of that; once the
    /// note has text it is back to once a second.
    func testFirstLiveTextDoesNotWaitAWholeSecond() async throws {
        let live = StartTestASR(texts: [nil, nil, "первые слова"])
        let capture = CaptureSession(sourceFactory: { StartTestMicrophone() }, liveFactory: { live })
        capture.allowsNoteCardAnalysis = false
        defer { capture.finishForTermination() }

        await capture.start()
        let note = try XCTUnwrap(capture.recordingURL)
        defer { remove(note) }
        await waitUntil { await live.refreshTimes.count >= 4 }
        XCTAssertEqual(capture.liveText, "первые слова")

        let times = await live.refreshTimes
        XCTAssertLessThan(times[2] - times[0], .milliseconds(900), "the first words waited for the one-second pace")
        XCTAssertGreaterThan(times[3] - times[2], .milliseconds(900), "with text on screen the pace is one second")
        await capture.stop()
    }

    /// A read needs half a second of sound: with less, the first look waits for the rest
    /// instead of asking in vain.
    func testTheFirstReadWaitsForEnoughSound() async throws {
        let mic = StartTestMicrophone(secondsDuringStart: 0.2)
        let live = StartTestASR(texts: ["слова"])
        let capture = CaptureSession(sourceFactory: { mic }, liveFactory: { live })
        capture.allowsNoteCardAnalysis = false
        defer { capture.finishForTermination() }

        await capture.start()
        let started = ContinuousClock.now
        let note = try XCTUnwrap(capture.recordingURL)
        defer { remove(note) }
        await waitUntil { await !live.refreshTimes.isEmpty }
        let times = await live.refreshTimes
        let first = try XCTUnwrap(times.first)
        XCTAssertGreaterThan(first - started, .milliseconds(150), "the first read did not wait for the missing sound")
        XCTAssertLessThan(first - started, .milliseconds(1_500))
        await capture.stop()
    }

    func testSampleStoreCountsWhatTheLiveReaderHasNotTaken() {
        let store = WimmDocumentUI.SampleStore()
        XCTAssertEqual(store.unreadForLive, 0)
        store.append([Float](repeating: 0.1, count: 3_000))
        XCTAssertEqual(store.unreadForLive, 3_000)
        _ = store.takeForLive()
        XCTAssertEqual(store.unreadForLive, 0)
        store.append([Float](repeating: 0.1, count: 500))
        XCTAssertEqual(store.unreadForLive, 500)
        store.discardForLive()
        XCTAssertEqual(store.unreadForLive, 0)
    }
}

/// What the library folder held at each sidecar write, by sidecar name.
private final class SidecarWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var writes: [(sidecar: String, audio: [String])] = []

    func record(sidecar: String, audioPresent: [String]) {
        lock.withLock { writes.append((sidecar, audioPresent)) }
    }

    func first(for sidecar: String) -> [String]? {
        lock.withLock { writes.first { $0.sidecar == sidecar }?.audio }
    }
}

/// A microphone that can already deliver sound while its start is still returning,
/// as a real engine does before the note's file is attached.
private final class StartTestMicrophone: LiveAudioSource, @unchecked Sendable {
    private let secondsDuringStart: Double
    private let startDelay: TimeInterval
    private let refusesAccess: Bool
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!

    init(secondsDuringStart: Double = 0, startDelay: TimeInterval = 0, refusesAccess: Bool = false) {
        self.secondsDuringStart = secondsDuringStart
        self.startDelay = startDelay
        self.refusesAccess = refusesAccess
    }

    func requestAccess() async throws {
        if refusesAccess {
            throw NSError(domain: "MicrophoneAudioSource", code: 2001,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied"])
        }
    }

    func start(bufferHandler: @escaping LiveAudioBufferHandler,
               completionHandler _: @escaping LiveAudioCompletionHandler) throws -> AVAudioFormat {
        if startDelay > 0 { Thread.sleep(forTimeInterval: startDelay) }
        let chunkFrames = 800 // 50 ms at 16 kHz
        for chunk in 0..<Int((secondsDuringStart / 0.05).rounded()) {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else { continue }
            buffer.frameLength = AVAudioFrameCount(chunkFrames)
            if let data = buffer.floatChannelData?[0] {
                for i in 0..<chunkFrames { data[i] = sin(Float(chunk * chunkFrames + i) / 8) * 0.3 }
            }
            bufferHandler(buffer)
        }
        return format
    }

    func stop() {}
}

/// Answers each refresh with the next scripted text (then nil) and remembers when it was asked.
private actor StartTestASR: CaptureLiveTranscribing {
    private var texts: [String?]
    private(set) var refreshTimes: [ContinuousClock.Instant] = []
    private(set) var appended = 0
    private var last = ""

    init(texts: [String?]) { self.texts = texts }

    func prepare() async throws {}
    func append(_ samples: [Float]) async { appended += samples.count }
    func refresh() async throws -> String? {
        refreshTimes.append(.now)
        guard !texts.isEmpty, let text = texts.removeFirst() else { return nil }
        last = text
        return text
    }
    func finish() async throws -> String { last }
}
