import XCTest
import WimmInfrastructure
@testable import WimmStudio

/// The web voice loads nothing at launch and runs no timer: it wakes on the command file.
@MainActor
final class ExternalShoulderVoiceWatchTests: XCTestCase {
    private final class RecordingVoice: ShoulderVoiceOutput {
        var isReady = false
        var onLineStarted: ((Int) -> Void)?
        var onIdle: (() -> Void)?
        var onFailure: (() -> Void)?
        var prepares = 0
        var warmUps = 0
        var stops = 0
        var lines: [String] = []

        func prepare() { prepares += 1 }
        func warmUp() { warmUps += 1 }
        func stop() { stops += 1 }
        func enqueue(_ text: String, speaker: ShoulderSpeaker, index: Int, voice: TeraSpeech.Voice?, speed: Float?) {
            lines.append(text)
        }
    }

    private var voice: RecordingVoice!
    private var external: ExternalShoulderVoice!

    /// Built per test, not in `setUp`: the fixture lives on the main actor.
    private func makeVoice() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voice-watch-\(UUID().uuidString)")
        let voice = RecordingVoice()
        let external = ExternalShoulderVoice(player: voice, directory: directory)
        self.voice = voice
        self.external = external
        addTeardownBlock { @MainActor in
            external.stop()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func append(_ line: String) throws {
        let handle = try FileHandle(forWritingTo: external.commandsURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    /// The watcher answers on the main queue; the test gives it room instead of reading the file itself.
    private func wait(for condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "the command was not picked up", file: file, line: line)
    }

    private func events() -> [[String: Any]] {
        let text = (try? String(contentsOf: external.eventsURL, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    func testStartLoadsNoModel() async throws {
        makeVoice()
        external.start()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(voice.prepares, 0)
        XCTAssertEqual(voice.warmUps, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: external.commandsURL.path))
    }

    func testPanelStartLoadsTheModelOnlyOnceStarted() {
        makeVoice()
        external.panelStarting()
        XCTAssertEqual(voice.prepares, 0)
        external.start()
        external.panelStarting()
        XCTAssertEqual(voice.prepares, 1)
    }

    func testPrepareCommandIsHeardWithoutATimer() async throws {
        makeVoice()
        external.start()
        try append(#"{"action":"prepare","id":"p1"}"#)
        await wait(for: { voice.prepares == 1 })
        XCTAssertEqual(voice.warmUps, 1)
        XCTAssertEqual(events().first?["event"] as? String, "ack")
        XCTAssertEqual(events().first?["id"] as? String, "p1")
    }

    func testLineBeforeTheModelIsReadyAnswersNotReadyAndStartsTheLoad() async throws {
        makeVoice()
        external.start()
        try append(#"{"action":"speak","id":"s1","turn":"t1","index":0,"speaker":"angel","text":"Привет."}"#)
        await wait(for: { voice.prepares == 1 })
        XCTAssertEqual(voice.lines, [])
        XCTAssertEqual(events().first?["ready"] as? Bool, false)

        voice.isReady = true
        try append(#"{"action":"speak","id":"s2","turn":"t1","index":1,"speaker":"demon","text":"Ну да."}"#)
        await wait(for: { voice.lines == ["Ну да."] })
        XCTAssertEqual(events().last?["ready"] as? Bool, true)
    }

    func testCommandsWrittenBeforeStartAreNotReplayed() async throws {
        makeVoice()
        try FileManager.default.createDirectory(at: external.commandsURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("{\"action\":\"prepare\"}\n".utf8).write(to: external.commandsURL)
        external.start()
        try append(#"{"action":"stop"}"#)
        await wait(for: { voice.stops == 1 })
        XCTAssertEqual(voice.prepares, 0)
    }

    func testFileStartedOverByTheServerIsStillHeard() async throws {
        makeVoice()
        external.start()
        try append(#"{"action":"prepare"}"#)
        await wait(for: { voice.prepares == 1 })
        // The server empties a command file that grew large.
        try Data().write(to: external.commandsURL)
        try append(#"{"action":"stop"}"#)
        await wait(for: { voice.stops == 1 })
    }

    func testRemovedFileIsWatchedAgain() async throws {
        makeVoice()
        external.start()
        try FileManager.default.removeItem(at: external.commandsURL)
        await wait(for: { FileManager.default.fileExists(atPath: external.commandsURL.path) })
        try append(#"{"action":"prepare"}"#)
        await wait(for: { voice.prepares == 1 })
    }

    func testStoppedVoiceHearsNothing() async throws {
        makeVoice()
        external.start()
        external.stop()
        try append(#"{"action":"prepare"}"#)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(voice.prepares, 0)
    }
}
