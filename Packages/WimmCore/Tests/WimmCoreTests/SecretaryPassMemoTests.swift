import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// The backlog scan keeps what it learned about each note (`SecretaryPassMemo`) and skips a
/// library that did not move. Whatever it keeps, its answer must be the one a scan that
/// reads every note gives.
final class SecretaryPassMemoTests: XCTestCase {
    private var root: URL!
    private var notes: URL { root.appendingPathComponent("Recordings") }
    private var document: URL { root.appendingPathComponent("docs/me.md") }
    private var store: AgentMarkStore!
    private let boundary = Date(timeIntervalSince1970: 1_000_000)

    private final class Counter { var value = 0 }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pass-memo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        store = AgentMarkStore(directory: root.appendingPathComponent("AgentState"))
        try setBoundary(1_000_000)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: Fixture

    private func note(_ name: String) -> URL { notes.appendingPathComponent(name) }

    private func stamp(_ seconds: TimeInterval) -> String { ISO8601.string(from: Date(timeIntervalSince1970: seconds)) }

    private func setBoundary(_ seconds: TimeInterval) throws {
        let date = Date(timeIntervalSince1970: seconds)
        try store.setPass(.init(asOf: date, cursor: nil, comment: nil, setAt: date))
    }

    /// An audio note: a media file and a sidecar with one transcription run.
    private func record(_ name: String, transcript: String?, at run: TimeInterval, live: String? = nil,
                        canceled: Bool = false) throws {
        try Data("audio".utf8).write(to: note(name))
        var transcription: [String: Any] = ["startedAt": stamp(run)]
        if let transcript { transcription["transcript"] = transcript }
        if let live { transcription["localTranscript"] = live }
        var sidecar: [String: Any] = ["transcription": transcription]
        if canceled { sidecar["isCanceled"] = true }
        try JSONSerialization.data(withJSONObject: sidecar).write(to: FileStore.metadataURL(forRecordingURL: note(name)))
    }

    /// A later run with another text, written the way the app writes a sidecar.
    private func rerun(_ name: String, transcript: String, at run: TimeInterval) {
        FileStore.upsertMetadata(for: note(name), updates: ["transcription": ["transcript": transcript, "startedAt": stamp(run)]])
    }

    /// Marks the note as it is on disk now.
    private func markAsRead(_ name: String, status: AgentMarkStore.Mark.Status = .applied) throws {
        let now = NoteFingerprint.read(forRecordingURL: note(name))
        let mark = AgentMarkStore.Mark(status: status, source: nil, markedAt: boundary, noteId: name,
                                       text: now.text, analysis: now.analysis, wording: now.wording)
        try store.update([name: mark])
    }

    private func listing() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: notes.path)) ?? [])
            .filter { !$0.hasSuffix(".meta.json") }.sorted().map(note)
    }

    /// The same library three ways: through `memo`, through an empty memo (every note read),
    /// and through the readers the scan used before it kept anything. All three must agree.
    private func scan(_ memo: SecretaryPassMemo, file: StaticString = #filePath, line: UInt = #line) async throws -> SecretaryPassScan {
        let files = listing()
        let kept = await SecretaryPassPlanner.scan(marks: store, recordings: { files }, memo: memo)
        let cold = await SecretaryPassPlanner.scan(marks: store, recordings: { files }, memo: SecretaryPassMemo(file: nil))
        let old = await SecretaryPassPlanner.scan(
            marks: store, recordings: { files },
            fingerprint: { NoteFingerprint.read(forRecordingURL: $0) },
            kinds: { NoteChangeKind.kinds(forRecordingURL: $0, since: $1) })
        XCTAssertEqual(kept, cold, "the memo changed the answer", file: file, line: line)
        XCTAssertEqual(kept, old, "the scan no longer answers as the per-note readers do", file: file, line: line)
        return try XCTUnwrap(kept, file: file, line: line)
    }

    private func bytes(_ texts: String...) -> Int { texts.reduce(0) { $0 + $1.utf8.count } }

    // MARK: The memo

    func testMemoizedScanAnswersLikeAColdOneThroughEveryKindOfChange() async throws {
        try record("fresh.m4a", transcript: "новая заметка", at: 1_500_000)
        try record("read.m4a", transcript: "прочитано", at: 1_500_000)
        try markAsRead("read.m4a")
        try record("rerun.m4a", transcript: "первый прогон", at: 1_200_000)
        try markAsRead("rerun.m4a", status: .noise)
        try record("early.m4a", transcript: "до границы", at: 1_100_000)
        try markAsRead("early.m4a")
        try record("live.m4a", transcript: nil, at: 1_500_000, live: " живой текст ")
        try record("canceled.m4a", transcript: "отменено", at: 1_500_000, canceled: true)
        try Data("набранная заметка\n".utf8).write(to: note("typed.txt"))
        try markAsRead("typed.txt")
        try record("old.m4a", transcript: "до прошлого прохода", at: 400_000)
        for url in [note("old.m4a"), FileStore.metadataURL(forRecordingURL: note("old.m4a"))] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 500_000)], ofItemAtPath: url.path)
        }

        let memo = SecretaryPassMemo(file: nil)
        let first = try await scan(memo)
        XCTAssertEqual(first.pending, 2, "fresh and live; the marked notes are as marked, one is canceled, one is old")
        XCTAssertEqual(first.unmarked, 2)
        XCTAssertEqual(first.pendingBytes, bytes("новая заметка", "живой текст"))
        let firstReads = memo.sidecarReads
        XCTAssertEqual(firstReads, 7, "every note changed since the boundary once, old.m4a never")

        let again = try await scan(memo)
        XCTAssertEqual(again, first)
        XCTAssertEqual(memo.sidecarReads, firstReads, "nothing changed: no sidecar is parsed again")

        // A sidecar change: a new run with other words.
        rerun("rerun.m4a", transcript: "второй прогон, совсем другой текст", at: 1_600_000)
        let afterRerun = try await scan(memo)
        XCTAssertEqual(afterRerun.pending, 3)
        XCTAssertEqual(afterRerun.unmarked, 2)
        XCTAssertEqual(afterRerun.pendingBytes, first.pendingBytes + bytes("второй прогон, совсем другой текст"))
        XCTAssertEqual(memo.sidecarReads, firstReads + 1, "only the rewritten sidecar, and once for all its answers")

        // A text-file change: the sidecar (there is none) did not move.
        try Data("набранная заметка, дописанная\n".utf8).write(to: note("typed.txt"))
        let afterTyping = try await scan(memo)
        XCTAssertEqual(afterTyping.pending, 4)
        XCTAssertEqual(afterTyping.pendingBytes, afterRerun.pendingBytes + bytes("набранная заметка, дописанная"))

        // A mark change: the same files under a new mark are compared again.
        let beforeMark = memo.sidecarReads
        try markAsRead("rerun.m4a")
        let afterMark = try await scan(memo)
        XCTAssertEqual(afterMark.pending, 3)
        XCTAssertEqual(afterMark.pendingBytes, afterTyping.pendingBytes - bytes("второй прогон, совсем другой текст"))
        XCTAssertEqual(memo.sidecarReads, beforeMark + 1)

        // A boundary change: early.m4a's new run counts only while the boundary is before it.
        rerun("early.m4a", transcript: "после границы", at: 1_500_000)
        let withEarly = try await scan(memo)
        XCTAssertEqual(withEarly.pending, 4)
        let beforeBoundary = memo.sidecarReads
        try setBoundary(1_550_000)
        let later = try await scan(memo)
        XCTAssertEqual(later.pending, 3, "the run of 1_500_000 is before the new boundary")
        XCTAssertEqual(later.boundary, Date(timeIntervalSince1970: 1_550_000))
        try setBoundary(1_000_000)
        let back = try await scan(memo)
        XCTAssertEqual(back, withEarly)
        XCTAssertEqual(memo.sidecarReads, beforeBoundary, "a moved boundary reads no note")

        // A sidecar rewritten in place keeps its inode and the folder's time.
        let sidecar = FileStore.metadataURL(forRecordingURL: note("live.m4a"))
        let handle = try FileHandle(forWritingTo: sidecar)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: ["transcription": ["localTranscript": "живой текст, длиннее"]]))
        try handle.close()
        let afterRewrite = try await scan(memo)
        XCTAssertEqual(afterRewrite.pendingBytes, back.pendingBytes - bytes("живой текст") + bytes("живой текст, длиннее"))

        // A deleted note.
        try FileManager.default.removeItem(at: note("fresh.m4a"))
        try FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: note("fresh.m4a")))
        let afterDelete = try await scan(memo)
        XCTAssertEqual(afterDelete.pending, afterRewrite.pending - 1)
        XCTAssertEqual(afterDelete.unmarked, 1)
        XCTAssertEqual(afterDelete.pendingBytes, afterRewrite.pendingBytes - bytes("новая заметка"))
    }

    func testSavedMemoServesTheNextProcessAndABadFileOnlyMeansReadingAgain() async throws {
        try record("fresh.m4a", transcript: "новая заметка", at: 1_500_000)
        try record("rerun.m4a", transcript: "первый прогон", at: 1_200_000)
        try markAsRead("rerun.m4a")
        rerun("rerun.m4a", transcript: "второй прогон", at: 1_600_000)
        try record("canceled.m4a", transcript: "отменено", at: 1_500_000, canceled: true)
        let file = root.appendingPathComponent("AgentState/SecretaryPassScan/notes.plist")

        let first = try await scan(SecretaryPassMemo(file: file))
        XCTAssertEqual(first.pending, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        let relaunched = SecretaryPassMemo(file: file)
        let second = try await scan(relaunched)
        XCTAssertEqual(second, first)
        XCTAssertEqual(relaunched.sidecarReads, 0, "the first scan of a new process reads no unchanged note")

        let otherBuild = SecretaryPassMemo(file: file, version: "another build")
        let third = try await scan(otherBuild)
        XCTAssertEqual(third, first)
        XCTAssertEqual(otherBuild.sidecarReads, 3, "answers saved by another build are not trusted")

        try Data("not a property list".utf8).write(to: file)
        let afterDamage = SecretaryPassMemo(file: file)
        let fourth = try await scan(afterDamage)
        XCTAssertEqual(fourth, first)
        XCTAssertEqual(afterDamage.sidecarReads, 3)
        let repaired = SecretaryPassMemo(file: file)
        _ = try await scan(repaired)
        XCTAssertEqual(repaired.sidecarReads, 0, "the damaged file was replaced")
    }

    // MARK: The whole scan

    func testUnmovedLibraryIsAnsweredWithoutAListingAndEveryMoveIsSeen() async throws {
        try record("a.m4a", transcript: "раз", at: 1_500_000)
        try record("b.m4a", transcript: "два", at: 1_500_000)
        let memo = SecretaryPassMemo(file: nil)
        let listings = Counter()
        func scan() async -> SecretaryPassScan? {
            await SecretaryPassPlanner.scan(marks: store, recordings: { listings.value += 1; return self.listing() },
                                            folders: [notes], memo: memo)
        }
        func folderTime() throws -> Date? {
            try FileManager.default.attributesOfItem(atPath: notes.path)[.modificationDate] as? Date
        }

        let first = await scan()
        XCTAssertEqual(first?.pending, 2)
        XCTAssertEqual(first?.pendingBytes, bytes("раз", "два"))
        XCTAssertEqual(listings.value, 1)
        let reads = memo.sidecarReads
        let again = await scan()
        XCTAssertEqual(again, first)
        XCTAssertEqual(listings.value, 1, "nothing moved: no listing")
        XCTAssertEqual(memo.sidecarReads, reads)

        // A rewrite in place does not move the folder's own time; the scan must still see it.
        let before = try folderTime()
        let handle = try FileHandle(forWritingTo: FileStore.metadataURL(forRecordingURL: note("a.m4a")))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: ["transcription": ["transcript": "раз, два, три", "startedAt": stamp(1_600_000)]]))
        try handle.close()
        XCTAssertEqual(try folderTime(), before)
        let rewritten = await scan()
        XCTAssertEqual(listings.value, 2)
        XCTAssertEqual(rewritten?.pendingBytes, bytes("раз, два, три", "два"))

        try markAsRead("b.m4a")
        let marked = await scan()
        XCTAssertEqual(listings.value, 3, "the marks file moved")
        XCTAssertEqual(marked?.pending, 1)

        try setBoundary(1_100_000)
        let moved = await scan()
        XCTAssertEqual(listings.value, 4, "the boundary moved")
        XCTAssertEqual(moved?.boundary, Date(timeIntervalSince1970: 1_100_000))
        XCTAssertEqual(moved?.pending, 1)

        try FileManager.default.removeItem(at: note("a.m4a"))
        try FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: note("a.m4a")))
        let deleted = await scan()
        XCTAssertEqual(listings.value, 5)
        XCTAssertEqual(deleted?.pending, 0)
        XCTAssertNil(deleted?.oldestPending)

        let quiet = await scan()
        XCTAssertEqual(quiet, deleted)
        XCTAssertEqual(listings.value, 5)
    }

    /// A link's own stamp says nothing about its target, so such a note is read every time
    /// and the folder check looks through the link.
    func testSidecarBehindASymbolicLinkIsNeverAnsweredFromMemory() async throws {
        func sidecar(_ live: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["transcription": ["localTranscript": live]])
        }
        try Data("audio".utf8).write(to: note("linked.m4a"))
        let target = root.appendingPathComponent("elsewhere.json")
        try sidecar("раз").write(to: target)
        try FileManager.default.createSymbolicLink(at: note("linked.meta.json"), withDestinationURL: target)
        let memo = SecretaryPassMemo(file: nil)
        func scan() async -> SecretaryPassScan? {
            await SecretaryPassPlanner.scan(marks: store, recordings: { self.listing() }, folders: [notes], memo: memo)
        }

        let first = await scan()
        XCTAssertEqual(first?.pendingBytes, bytes("раз"))
        try sidecar("раз, два").write(to: target)
        let second = await scan()
        XCTAssertEqual(second?.pendingBytes, bytes("раз, два"))
    }

    // MARK: Holds

    private func writeRegistry(held: Bool) throws {
        var row: [String: Any] = ["source_id": "S1", "path": "../Recordings/held.meta.json", "note_file": "held.m4a",
                                  "status": "noise", "reason": "old"]
        if held {
            row["user_exclusion"] = ["active": true, "authority": "user", "scope": "source",
                                     "resume": "explicit_user_release", "reason": "user said hold"]
        }
        let registry = document.deletingPathExtension().appendingPathExtension("sources.json")
        try JSONSerialization.data(withJSONObject: ["sources": [row], "source_count": 1, "counts": ["noise": 1]],
                                   options: [.prettyPrinted, .sortedKeys]).write(to: registry)
    }

    /// Preparation never offers a held note, so the backlog a workspace scan reports must not
    /// count it either: Алёна's question is about the packet a pass would be given.
    func testWorkspaceScanLeavesOutHeldNotesAndFollowsTheRegistry() async throws {
        for name in ["docs", "secretary/protocol", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try "# Документ\n\nТекст.\n".write(to: document, atomically: true, encoding: .utf8)
        try writeRegistry(held: true)
        try record("held.m4a", transcript: "на удержании", at: 1_500_000)
        try record("free.m4a", transcript: "свободная", at: 1_500_000)
        let workspace = try XCTUnwrap(SecretaryWorkspace(document: document))
        let memo = SecretaryPassMemo(file: nil)
        let files = listing()

        let plain = await SecretaryPassPlanner.scan(marks: store, recordings: { files }, memo: memo)
        XCTAssertEqual(plain?.pending, 2, "a scan that is told of no hold counts both")

        let holds = SecretaryPassPlanner.heldNotes(workspace, memo: memo)
        let offered = await SecretaryPassPlanner.scan(marks: store, recordings: { files }, held: holds.held,
                                                      heldVersion: holds.version, folders: [notes], memo: memo)
        XCTAssertEqual(offered?.pending, 1)
        XCTAssertEqual(offered?.pendingBytes, bytes("свободная"))
        let prepared = await SecretaryPassPlanner.scan(marks: store, recordings: { files },
                                                       held: SecretaryUserHold.heldNotes(workspace: workspace))
        XCTAssertEqual(offered, prepared, "the count preparation itself plans with")

        // Released in the registry: its stamp moves, so neither the holds nor the last scan are reused.
        try writeRegistry(held: false)
        let released = SecretaryPassPlanner.heldNotes(workspace, memo: memo)
        XCTAssertNotEqual(released.version, holds.version)
        let after = await SecretaryPassPlanner.scan(marks: store, recordings: { files }, held: released.held,
                                                    heldVersion: released.version, folders: [notes], memo: memo)
        XCTAssertEqual(after?.pending, 2)
    }

    // MARK: What the memo is made of

    func testContentStampAnswersLikeTheChangeKindsAtEveryBoundary() {
        let sidecar: [String: Any] = [
            "transcription": ["transcript": "новый", "startedAt": stamp(2_000),
                              "previousRuns": [["transcript": "старый", "replacedAt": stamp(3_000)]]],
            "noteCard": ["refined_text": "правка", "refined_edited_at": stamp(4_000), "processed_at": stamp(9_000)],
            "syncUpdatedAt": stamp(9_000),
        ]
        let facts = NotePassFacts(sidecar: sidecar)
        XCTAssertEqual(facts.contentStamp, Date(timeIntervalSince1970: 4_000), "analysis and sync stamps are no content change")
        XCTAssertFalse(facts.isCanceled)
        let audio = URL(fileURLWithPath: "/tmp/pass-memo-no-such-note.m4a")
        for moment in [1_999.0, 2_000, 2_001, 3_000, 3_001, 4_000, 4_001, 9_000] {
            let since = Date(timeIntervalSince1970: moment)
            let kinds = NoteChangeKind.kinds(RecallSidecar(sidecar), since: since)
            XCTAssertEqual(facts.hasContentChange(audio, since: since), kinds.contains(.transcript) || kinds.contains(.edited),
                           "since \(moment)")
        }
        XCTAssertEqual(NotePassFacts(sidecar: [:]), NotePassFacts(contentStamp: nil, isCanceled: false))
        XCTAssertTrue(NotePassFacts(sidecar: ["isCanceled": true]).isCanceled)
    }

    func testMarksFileStampMovesWithAWriteAndOnlyWithAWrite() throws {
        XCTAssertNil(AgentMarkStore(directory: root.appendingPathComponent("no-marks")).fileStamp())
        let first = try XCTUnwrap(store.fileStamp())
        _ = try store.marks()
        _ = try store.pass()
        XCTAssertEqual(store.fileStamp(), first, "reading the marks is no write")
        try store.update(["a.m4a": AgentMarkStore.Mark(status: .applied, source: nil, markedAt: boundary, noteId: "a",
                                                        text: "t", analysis: "a")])
        XCTAssertNotEqual(store.fileStamp(), first)
    }
}
