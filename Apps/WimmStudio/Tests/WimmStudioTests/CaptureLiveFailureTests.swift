import XCTest
@preconcurrency import AVFoundation
@testable import WimmStudio
@testable import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// The 16 kHz copy of a running note stays small whether or not the live
/// transcriber runs: a note whose Parakeet model could not load used to keep
/// every sample until it ended and then hand them all to the dead transcriber.
final class SampleStoreTests: XCTestCase {
    private func oneSecond() -> [Float] { [Float](repeating: 0.1, count: 16_000) }

    private func held(_ store: WimmDocumentUI.SampleStore) -> Int {
        store.slice(from: 0, to: store.total).count
    }

    func testLiveReaderKeepsTheStoreSmall() {
        let store = WimmDocumentUI.SampleStore()
        for _ in 0..<10 {
            store.append(oneSecond())
            _ = store.takeForLive()
            store.release(before: store.total)
        }
        XCTAssertEqual(store.total, 160_000)
        XCTAssertLessThanOrEqual(held(store), 16_000)
    }

    func testWithoutALiveReaderReleaseAloneKeepsEverything() {
        // Why `discardForLive` exists: nothing is cut while samples wait for the live reader.
        let store = WimmDocumentUI.SampleStore()
        for _ in 0..<5 {
            store.append(oneSecond())
            store.release(before: store.total)
        }
        XCTAssertEqual(held(store), 80_000)
    }

    func testDiscardForLiveBoundsTheStoreAfterLiveFailure() {
        let store = WimmDocumentUI.SampleStore()
        for _ in 0..<60 {
            store.append(oneSecond())
            store.discardForLive()
            store.release(before: store.total)
        }
        XCTAssertEqual(store.total, 960_000)
        XCTAssertLessThanOrEqual(held(store), 16_000)
        XCTAssertEqual(store.takeForLive(), [])
    }

    func testDiscardForLiveKeepsWhatAnOpenAnchorNeeds() {
        let store = WimmDocumentUI.SampleStore()
        for _ in 0..<3 {
            store.append(oneSecond())
            store.discardForLive()
            store.release(before: store.total)
        }
        let anchorStart = store.total
        // While an anchor listens nobody releases; the live side still discards.
        for _ in 0..<4 {
            store.append(oneSecond())
            store.discardForLive()
        }
        XCTAssertEqual(store.slice(from: anchorStart, to: store.total).count, 64_000)
        store.release(before: store.total)
        XCTAssertLessThanOrEqual(held(store), 16_000)
    }
}

@MainActor
final class CaptureLiveFailureTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    func testAFailedLiveTranscriberIsNotFedTheNoteAtItsEnd() async throws {
        let mic = FailureTestMicrophone()
        let live = FailingLiveASR()
        let capture = CaptureSession(sourceFactory: { mic }, liveFactory: { live })
        capture.allowsNoteCardAnalysis = false
        var finalized: [Result<String, Error>] = []
        capture.onLiveFinalized = { _, _, result in finalized.append(result) }
        defer { capture.finishForTermination() }

        await capture.start()
        XCTAssertEqual(capture.phase, .recording)
        let note = try XCTUnwrap(capture.recordingURL)
        defer {
            try? FileManager.default.removeItem(at: note)
            try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: note))
        }
        await waitUntil { capture.errorMessage?.hasPrefix("Parakeet") == true }
        mic.emit(seconds: 2, amplitude: 0.05)

        await capture.stop()
        await waitUntil { !finalized.isEmpty }
        let appended = await live.appendedSamples
        let finished = await live.finishCount
        XCTAssertEqual(appended, 0, "the dead transcriber must not get the note's samples")
        XCTAssertEqual(finished, 0)
        guard case .some(.failure) = finalized.first else { return XCTFail("a note without a live transcriber has no live result") }
    }
}

private actor FailingLiveASR: CaptureLiveTranscribing {
    struct Unavailable: LocalizedError {
        var errorDescription: String? { "test model missing" }
    }

    var appendedSamples = 0
    var finishCount = 0

    func prepare() async throws { throw Unavailable() }
    func append(_ samples: [Float]) async { appendedSamples += samples.count }
    func refresh() async throws -> String? { nil }
    func finish() async throws -> String {
        finishCount += 1
        return ""
    }
}

private final class FailureTestMicrophone: LiveAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: LiveAudioBufferHandler?
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!

    func requestAccess() async throws {}

    func start(
        bufferHandler: @escaping LiveAudioBufferHandler,
        completionHandler _: @escaping LiveAudioCompletionHandler
    ) throws -> AVAudioFormat {
        lock.lock()
        handler = bufferHandler
        lock.unlock()
        return format
    }

    func emit(seconds: Double, amplitude: Float) {
        lock.lock()
        let currentHandler = handler
        lock.unlock()
        guard let currentHandler else { return }
        let chunkFrames = 800 // 50 ms at 16 kHz
        let chunks = max(1, Int((seconds / 0.05).rounded()))
        for _ in 0..<chunks {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else { continue }
            buffer.frameLength = AVAudioFrameCount(chunkFrames)
            if let data = buffer.floatChannelData?[0] {
                for i in 0..<chunkFrames { data[i] = amplitude }
            }
            currentHandler(buffer)
        }
    }

    func stop() {
        lock.lock()
        handler = nil
        lock.unlock()
    }
}
