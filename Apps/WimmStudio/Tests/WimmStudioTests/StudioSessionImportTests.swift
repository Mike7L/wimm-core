import Foundation
import WimmDomain
import WimmInfrastructure
import XCTest
@testable import WimmStudio

/// When a log is read and which logs are not offered again. What a chat becomes is the core's (`sessions/tests.rs`).
final class StudioSessionImportTests: XCTestCase {
    private let fm = FileManager.default

    /// A home folder with room for Claude's logs, beside an empty library.
    private func makeHome() throws -> (home: URL, logs: URL) {
        _ = try openTestLibrary()
        let home = fm.temporaryDirectory.appendingPathComponent("session-import-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let logs = home.appendingPathComponent(".claude/projects/example")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        return (home, logs)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "StudioSessionImportTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func write(_ rows: [String], to log: URL, ago: TimeInterval = 7200) throws {
        try Data(rows.joined(separator: "\n").utf8).write(to: log)
        try setAge(ago, of: log)
    }

    private func setAge(_ ago: TimeInterval, of file: URL) throws {
        // Whole seconds, so that the same date can be set again.
        let date = Date(timeIntervalSince1970: (now - ago).rounded())
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    private let now = Date().timeIntervalSince1970

    private func said(_ text: String) -> String {
        #"{"type":"user","timestamp":"2026-11-05T10:00:00.000Z","message":{"role":"user","content":"\#(text)"}}"#
    }

    func testAnIdleChatIsImportedOnceAndWrittenAgainWhenItWentOn() async throws {
        let (home, logs) = try makeHome()
        let log = logs.appendingPathComponent("\(UUID()).jsonl")
        try write([said("Первый вопрос")], to: log, ago: 60)
        let importer = StudioSessionImport(home: home)
        let whileActive = await importer.run()
        XCTAssertEqual(whileActive, [])

        try setAge(7200, of: log)
        let first = await importer.run()
        let note = try XCTUnwrap(first.first)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(note.deletingLastPathComponent().path, FileStore.recordingsDirectory().path)
        XCTAssertTrue(try String(contentsOf: note, encoding: .utf8).contains("Первый вопрос"))
        let again = await StudioSessionImport(home: home).run()
        XCTAssertEqual(again, [])

        try write([said("Первый вопрос"), said("Второй вопрос")], to: log)
        try setAge(9000, of: note)
        let continued = await importer.run()
        XCTAssertEqual(continued, [note])
        XCTAssertTrue(try String(contentsOf: note, encoding: .utf8).contains("Второй вопрос"))
    }

    func testALogThatGaveNothingIsNotReadAgainAfterARestart() async throws {
        let (home, logs) = try makeHome(), defaults = try makeDefaults()
        let log = logs.appendingPathComponent("\(UUID()).jsonl")
        // No prompt, no note.
        try write([#"{"type":"summary","summary":"Пусто"}"#], to: log)
        let first = await StudioSessionImport(home: home, defaults: defaults).run()
        XCTAssertEqual(first, [])

        // The same version (same date) is not opened again, whatever the file holds now.
        try write([said("Вопрос")], to: log)
        let afterRestart = await StudioSessionImport(home: home, defaults: defaults).run()
        XCTAssertEqual(afterRestart, [])

        // A new version is read.
        try setAge(7100, of: log)
        let changed = await StudioSessionImport(home: home, defaults: defaults).run()
        XCTAssertEqual(changed.count, 1)
    }

    func testARefusedLogIsTriedAgainAndAGoneOneIsForgotten() async throws {
        let (home, logs) = try makeHome(), defaults = try makeDefaults()
        let broken = logs.appendingPathComponent("\(UUID()).jsonl"), empty = logs.appendingPathComponent("\(UUID()).jsonl")
        try write(["{ не JSON"], to: broken)
        try write([#"{"type":"summary","summary":"Пусто"}"#], to: empty)
        func ignored() -> [String] {
            (defaults.dictionary(forKey: "WimmStudio.sessionImport.ignoredVersions.v2") ?? [:]).keys.map { ($0 as NSString).lastPathComponent }
        }
        let importer = StudioSessionImport(home: home, defaults: defaults)
        let first = await importer.run()
        XCTAssertEqual(first, [])
        XCTAssertEqual(ignored(), [empty.lastPathComponent])

        try fm.removeItem(at: empty)
        try write([said("Вопрос")], to: broken)
        let second = await importer.run()
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(ignored(), [])
    }

    func testNoLogIsReadWhileRecording() async throws {
        let (home, logs) = try makeHome()
        try write([said("Вопрос")], to: logs.appendingPathComponent("\(UUID()).jsonl"))
        let importer = StudioSessionImport(home: home)
        let whileRecording = await importer.run(isRecording: { true })
        XCTAssertEqual(whileRecording, [])
        let afterwards = await importer.run(isRecording: { false })
        XCTAssertEqual(afterwards.count, 1)
    }
}
