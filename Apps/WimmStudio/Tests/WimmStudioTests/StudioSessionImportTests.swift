import Foundation
import SQLite3
import WimmInfrastructure
import XCTest
@testable import WimmStudio

final class StudioSessionImportTests: XCTestCase {
    func testImportsIdleSessionsOnceAndRecognizesPreviousCLIImports() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }

        let codex = home.appendingPathComponent(".codex/sessions")
        let claude = home.appendingPathComponent(".claude/projects/example")
        let recordings = home.appendingPathComponent("Recordings")
        for directory in [codex, claude, recordings] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let legacyID = UUID()
        let newID = UUID()
        let claudeID = UUID()
        let oldLog = codex.appendingPathComponent("rollout-\(legacyID).jsonl")
        let newLog = codex.appendingPathComponent("rollout-\(newID).jsonl")
        let claudeLog = claude.appendingPathComponent("\(claudeID).jsonl")
        let now = Date()
        let codexDialogue = """
        {"type":"session_meta","payload":{"timestamp":"2026-11-05T10:00:00Z","source":"vscode"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Codex prompt"}]}}
        {"type":"response_item","payload":{"type":"function_call_output","output":"Internal tool result"}}
        """
        for url in [oldLog, newLog] {
            try Data(codexDialogue.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-7200)], ofItemAtPath: url.path)
        }
        try Data("""
        {"type":"user","timestamp":"2026-11-05T10:00:00.000Z","message":{"role":"user","content":"Claude prompt"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Claude reply"}]}}
        """.utf8).write(to: claudeLog)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: claudeLog.path)
        let secretaryCodex = codex.appendingPathComponent("rollout-\(UUID()).jsonl")
        let secretaryClaude = claude.appendingPathComponent("\(UUID()).jsonl")
        let secretaryPath = "/work/_ME/secretary/runs/example/packet-1"
        let codexRun = codexDialogue.replacingOccurrences(of: "\"source\":\"vscode\"", with: "\"source\":\"vscode\",\"cwd\":\"\(secretaryPath)\"")
        let claudeRun = """
        {"type":"user","cwd":"\(secretaryPath)","timestamp":"2026-11-05T10:00:00Z","message":{"role":"user","content":"Secretary packet"}}
        """
        for (url, body) in [(secretaryCodex, codexRun), (secretaryClaude, claudeRun)] {
            try Data(body.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-7200)], ofItemAtPath: url.path)
        }
        try Data("# Codex — Previous import\n\nСессия Codex \(legacyID)\n".utf8)
            .write(to: recordings.appendingPathComponent("previous.txt"))

        let importer = StudioSessionImport(home: home, recordings: recordings)
        let firstPass = await importer.run(now: now)
        XCTAssertEqual(firstPass.count, 1)
        let firstBody = try String(contentsOf: XCTUnwrap(firstPass.first), encoding: .utf8)
        XCTAssertTrue(firstBody.contains("Codex prompt"))
        XCTAssertFalse(firstBody.contains("Internal tool result"))

        let later = now.addingTimeInterval(7200)
        let secondPass = await importer.run(now: later)
        XCTAssertEqual(secondPass.count, 1)
        let secondBody = try String(contentsOf: XCTUnwrap(secondPass.first), encoding: .utf8)
        XCTAssertTrue(secondBody.contains("Claude reply"))

        let freshImporter = StudioSessionImport(home: home, recordings: recordings)
        let afterRestart = await freshImporter.run(now: later)
        XCTAssertTrue(afterRestart.isEmpty)

        // The Claude chat goes on: the same note gets the new text once the chat is idle again.
        let note = try XCTUnwrap(secondPass.first)
        let handle = try FileHandle(forWritingTo: claudeLog)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"Claude follow-up\"}}\n".utf8))
        try handle.close()
        let resumed = later.addingTimeInterval(7200)
        try fm.setAttributes([.modificationDate: later], ofItemAtPath: note.path)
        try fm.setAttributes([.modificationDate: resumed], ofItemAtPath: claudeLog.path)
        let whileActive = await freshImporter.run(now: resumed.addingTimeInterval(60))
        XCTAssertTrue(whileActive.isEmpty)
        let afterIdle = await freshImporter.run(now: resumed.addingTimeInterval(7200))
        XCTAssertEqual(afterIdle.map(\.lastPathComponent), [note.lastPathComponent])
        let updated = try String(contentsOf: note, encoding: .utf8)
        XCTAssertTrue(updated.contains("Claude reply"))
        XCTAssertTrue(updated.contains("Claude follow-up"))
        let unchanged = await freshImporter.run(now: resumed.addingTimeInterval(9000))
        XCTAssertTrue(unchanged.isEmpty)

        // A log that lost text never shrinks the note.
        try Data("{\"type\":\"user\",\"timestamp\":\"2026-11-05T10:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":\"Cut\"}}".utf8).write(to: claudeLog)
        let cutAt = Date().addingTimeInterval(3600)
        try fm.setAttributes([.modificationDate: cutAt], ofItemAtPath: claudeLog.path)
        let afterCut = await freshImporter.run(now: cutAt.addingTimeInterval(7200))
        XCTAssertTrue(afterCut.isEmpty)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), updated)
    }

    func testImportsAntigravityAndLeavesExistingCursorNotesReadable() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let recordings = home.appendingPathComponent("Recordings")
        let cursorID = UUID()
        let cursorDir = home.appendingPathComponent(".cursor/projects/p/agent-transcripts/\(cursorID)")
        let conversations = home.appendingPathComponent(".gemini/antigravity/conversations")
        for d in [cursorDir, conversations, recordings] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }

        let cursorLog = cursorDir.appendingPathComponent("\(cursorID).jsonl")
        try Data("""
        {"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Friday, Nov 6, 2026, 1:02 AM (UTC+1)</timestamp>\\n<user_query>\\nCursor question\\n</user_query>"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"Cursor answer"},{"type":"tool_use","name":"Shell","input":{"command":"secret tool call"}}]}}
        """.utf8).write(to: cursorLog)
        let savedCursorID = UUID()
        let savedCursorNote = recordings.appendingPathComponent("saved-cursor.txt")
        let savedCursorText = "# Cursor — Saved conversation\n\nСессия Cursor \(savedCursorID)\n\nSaved conversation\n"
        try Data(savedCursorText.utf8).write(to: savedCursorNote)

        func field(_ number: Int, bytes: [UInt8]) -> [UInt8] {
            let key = number << 3 | 2   // keys of fields >= 16 need two varint bytes
            let head: [UInt8] = key < 128 ? [UInt8(key)] : [UInt8(key & 0x7F | 0x80), UInt8(key >> 7)]
            return head + [UInt8(bytes.count)] + bytes
        }
        let user = field(19, bytes: field(2, bytes: Array("Anti question".utf8)))
        let time = field(5, bytes: field(1, bytes: [0x08, 0x80, 0xE2, 0xCF, 0xD0, 0x06]))
        let model = field(20, bytes: field(1, bytes: Array("Anti answer".utf8)))
        let agID = UUID()
        let dbURL = conversations.appendingPathComponent("\(agID).db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob)", nil, nil, nil)
        for (idx, type, payload) in [(0, 14, time + user), (1, 15, time + model)] {
            var st: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO steps VALUES (?,?,?)", -1, &st, nil)
            sqlite3_bind_int(st, 1, Int32(idx)); sqlite3_bind_int(st, 2, Int32(type))
            payload.withUnsafeBytes { _ = sqlite3_bind_blob(st, 3, $0.baseAddress, Int32(payload.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            sqlite3_step(st); sqlite3_finalize(st)
        }
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        sqlite3_close(db)
        try? fm.removeItem(atPath: dbURL.path + "-wal")
        try? fm.removeItem(atPath: dbURL.path + "-shm")

        let old = Date().addingTimeInterval(-7200)
        for url in [cursorLog, dbURL] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        let files = await StudioSessionImport(home: home, recordings: recordings).run()
        XCTAssertEqual(files.count, 1)
        let antigravityNote = try XCTUnwrap(files.first)
        let anti = try String(contentsOf: antigravityNote, encoding: .utf8)
        XCTAssertTrue(anti.contains("Anti question"))
        XCTAssertTrue(anti.contains("Anti answer"))
        let notes = try fm.contentsOfDirectory(atPath: recordings.path).filter { $0.hasSuffix(".txt") }
        XCTAssertEqual(Set(notes), [savedCursorNote.lastPathComponent, antigravityNote.lastPathComponent])
        XCTAssertEqual(try String(contentsOf: savedCursorNote, encoding: .utf8), savedCursorText)
        XCTAssertTrue(SessionJournal.isJournal(savedCursorNote))
    }

    func testSkipsScriptedRunsWhoseFirstPromptIsAJSONObject() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        // A packet replay started outside the workspace: only its first prompt gives it away.
        let claude = home.appendingPathComponent(".claude/projects/-tmp-scratchpad-ab")
        let recordings = home.appendingPathComponent("Recordings")
        for directory in [claude, recordings] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        let packet = #"{\"as_of\":\"2026-11-19T17:44:43+01:00\",\"document_blocks\":[{\"id\":\"b0\",\"text\":\"Документ\"}],\"sources\":[]}"#
        let replay = claude.appendingPathComponent("\(UUID()).jsonl")
        try Data("""
        {"type":"user","cwd":"/tmp/scratchpad/ab","timestamp":"2026-11-19T17:44:43Z","message":{"role":"user","content":"\(packet)"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"{\\"edits\\":[]}"}]}}
        """.utf8).write(to: replay)
        // A chat that only mentions JSON is still a chat.
        let chat = claude.appendingPathComponent("\(UUID()).jsonl")
        try Data("""
        {"type":"user","timestamp":"2026-11-19T18:00:00Z","message":{"role":"user","content":"{ это не JSON, а мысль в скобках }"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Понял"}]}}
        """.utf8).write(to: chat)
        let old = Date().addingTimeInterval(-7200)
        for url in [replay, chat] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }

        let files = await StudioSessionImport(home: home, recordings: recordings).run()
        XCTAssertEqual(files.count, 1)
        let body = try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8)
        XCTAssertTrue(body.contains("мысль в скобках"))
    }

    func testALogThatGaveNothingIsNotReadAgainAfterARestart() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "StudioSessionImportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? fm.removeItem(at: home)
            defaults.removePersistentDomain(forName: suite)
        }
        let claude = home.appendingPathComponent(".claude/projects/-tmp-work")
        let recordings = home.appendingPathComponent("Recordings")
        for directory in [claude, recordings] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        // A log with no prompt gives no note.
        let log = claude.appendingPathComponent("\(UUID()).jsonl")
        try Data(#"{"type":"summary","summary":"Пусто"}"#.utf8).write(to: log)
        let old = Date().addingTimeInterval(-7200)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: log.path)
        let first = await StudioSessionImport(home: home, recordings: recordings, defaults: defaults).run()
        XCTAssertTrue(first.isEmpty)

        // The same version (same date) is not opened again, whatever the file holds now.
        try Data(#"{"type":"user","timestamp":"2026-11-19T18:00:00Z","message":{"role":"user","content":"Вопрос"}}"#.utf8).write(to: log)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: log.path)
        let afterRestart = await StudioSessionImport(home: home, recordings: recordings, defaults: defaults).run()
        XCTAssertTrue(afterRestart.isEmpty)

        // A new version is read.
        try fm.setAttributes([.modificationDate: old.addingTimeInterval(60)], ofItemAtPath: log.path)
        let changed = await StudioSessionImport(home: home, recordings: recordings, defaults: defaults).run()
        XCTAssertEqual(changed.count, 1)
    }

    func testSkipsAgentsMdBlockAndAutomatedVoiceOrWakePrompts() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }

        let codex = home.appendingPathComponent(".codex/sessions")
        let conversations = home.appendingPathComponent(".gemini/antigravity/conversations")
        let recordings = home.appendingPathComponent("Recordings")
        for directory in [codex, conversations, recordings] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        // 1. Codex session starting with "# AGENTS.md instructions\n\n<INSTRUCTIONS>..." followed by real prompt
        let realCodexLog = codex.appendingPathComponent("rollout-\(UUID()).jsonl")
        try Data("""
        {"type":"session_meta","payload":{"timestamp":"2026-12-11T10:00:00Z","source":"vscode"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions\\n\\n<INSTRUCTIONS>\\nHuge instructions"}]}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Настоящий вопрос пользователя"}]}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Ответ"}]}}
        """.utf8).write(to: realCodexLog)

        // 2. Codex session with only <realtime_delegation>
        let delegationLog = codex.appendingPathComponent("rollout-\(UUID()).jsonl")
        try Data("""
        {"type":"session_meta","payload":{"timestamp":"2026-12-11T10:05:00Z","source":"vscode"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<realtime_delegation>\\n<source>transcript_tail_flush</source>"}]}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done"}]}}
        """.utf8).write(to: delegationLog)

        // 3. Antigravity DB with only <voice_instructions> / <talker_agent_context>
        func field(_ number: Int, bytes: [UInt8]) -> [UInt8] {
            let key = number << 3 | 2
            let head: [UInt8] = key < 128 ? [UInt8(key)] : [UInt8(key & 0x7F | 0x80), UInt8(key >> 7)]
            return head + [UInt8(bytes.count)] + bytes
        }
        let voiceUser = field(19, bytes: field(2, bytes: Array("<voice_instructions> Talker rules".utf8)))
        let talkerUser = field(19, bytes: field(2, bytes: Array("<talker_agent_context> [2026]".utf8)))
        let time = field(5, bytes: field(1, bytes: [0x08, 0x80, 0xE2, 0xCF, 0xD0, 0x06]))
        let model = field(20, bytes: field(1, bytes: Array("Talker reply".utf8)))
        let dbURL = conversations.appendingPathComponent("\(UUID()).db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob)", nil, nil, nil)
        for (idx, type, payload) in [(0, 14, time + voiceUser), (1, 14, time + talkerUser), (2, 15, time + model)] {
            var st: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO steps VALUES (?,?,?)", -1, &st, nil)
            sqlite3_bind_int(st, 1, Int32(idx)); sqlite3_bind_int(st, 2, Int32(type))
            payload.withUnsafeBytes { _ = sqlite3_bind_blob(st, 3, $0.baseAddress, Int32(payload.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            sqlite3_step(st); sqlite3_finalize(st)
        }
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        sqlite3_close(db)
        try? fm.removeItem(atPath: dbURL.path + "-wal")
        try? fm.removeItem(atPath: dbURL.path + "-shm")

        let old = Date().addingTimeInterval(-7200)
        for url in [realCodexLog, delegationLog, dbURL] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        let files = await StudioSessionImport(home: home, recordings: recordings).run()
        XCTAssertEqual(files.count, 1)
        let body = try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8)
        XCTAssertTrue(body.hasPrefix("# Codex — Настоящий вопрос пользователя\n"))
        XCTAssertFalse(body.contains("AGENTS.md instructions"))
    }
}
