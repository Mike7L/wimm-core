import XCTest
@testable import WimmiOSApp

@MainActor
final class StreamingTranscriberTapSafetyTests: XCTestCase {
    func testTapFormatValidation() {
        XCTAssertTrue(IOSStreamingTranscriber.isUsableTapFormat(sampleRate: 48000, channelCount: 1))
        XCTAssertFalse(IOSStreamingTranscriber.isUsableTapFormat(sampleRate: 0, channelCount: 1))
        XCTAssertFalse(IOSStreamingTranscriber.isUsableTapFormat(sampleRate: 44100, channelCount: 0))
        XCTAssertFalse(IOSStreamingTranscriber.isUsableTapFormat(sampleRate: .nan, channelCount: 1))
    }

    func testTapFormatMustMatchHardwareAfterRouteChange() {
        // AirPods HFP 16 kHz hardware while the stale node still reports 48 kHz.
        XCTAssertFalse(IOSStreamingTranscriber.tapFormatMatchesHardware(
            tapSampleRate: 48000, tapChannels: 1, hardwareSampleRate: 16000, hardwareChannels: 1))
        XCTAssertFalse(IOSStreamingTranscriber.tapFormatMatchesHardware(
            tapSampleRate: 0, tapChannels: 0, hardwareSampleRate: 0, hardwareChannels: 0))
        XCTAssertTrue(IOSStreamingTranscriber.tapFormatMatchesHardware(
            tapSampleRate: 16000, tapChannels: 1, hardwareSampleRate: 16000, hardwareChannels: 1))
    }

    func testRouteChangeRetryIsBounded() {
        XCTAssertNotNil(IOSStreamingTranscriber.routeChangeRetryDelay(afterAttempt: 0))
        XCTAssertNil(IOSStreamingTranscriber.routeChangeRetryDelay(afterAttempt: 3))
    }

    func testRouteChangeStartsLiveTextAgainOnlyWhenNoEngineRunsOrWaits() {
        // Live text gave up on the old route (2.12: a note that fell back from
        // AirPods to the iPhone mic): the next route change tries again.
        XCTAssertTrue(IOSStreamingTranscriber.restartsOnRouteChange(
            wanted: true, stopping: false, engineRunning: false, startPending: false))
        // A running engine reports its own configuration change.
        XCTAssertFalse(IOSStreamingTranscriber.restartsOnRouteChange(
            wanted: true, stopping: false, engineRunning: true, startPending: false))
        // A retry is already waiting: no second chain beside it.
        XCTAssertFalse(IOSStreamingTranscriber.restartsOnRouteChange(
            wanted: true, stopping: false, engineRunning: false, startPending: true))
        // No recording, or one that is being stopped.
        XCTAssertFalse(IOSStreamingTranscriber.restartsOnRouteChange(
            wanted: false, stopping: false, engineRunning: false, startPending: false))
        XCTAssertFalse(IOSStreamingTranscriber.restartsOnRouteChange(
            wanted: true, stopping: true, engineRunning: false, startPending: false))
    }

    func testRouteChangeWithoutARecordingDoesNothing() {
        let t = IOSStreamingTranscriber(locales: ["en-US"])
        t.audioRouteChanged()
        XCTAssertFalse(t.isTranscribing)
        t.stopTranscribing()
        t.audioRouteChanged()
        XCTAssertFalse(t.isTranscribing)
    }

    func testLiveTextPollRunsForTheWholeRecording() {
        // Not tied to the transcriber's own state: live text that gave up can
        // come back after a route change and must reach the screen then.
        XCTAssertTrue(IOSAudioRecorder.keepsPollingLiveText(
            cancelled: false, isRecording: true, liveTextStarted: true))
        XCTAssertFalse(IOSAudioRecorder.keepsPollingLiveText(
            cancelled: true, isRecording: true, liveTextStarted: true))
        XCTAssertFalse(IOSAudioRecorder.keepsPollingLiveText(
            cancelled: false, isRecording: false, liveTextStarted: true))
        XCTAssertFalse(IOSAudioRecorder.keepsPollingLiveText(
            cancelled: false, isRecording: true, liveTextStarted: false))
    }

    func testStopWithoutStartIsSafeRepeatedly() {
        let t = IOSStreamingTranscriber(locales: ["en-US"])
        t.stopTranscribing()
        t.stopTranscribing()
    }
}
