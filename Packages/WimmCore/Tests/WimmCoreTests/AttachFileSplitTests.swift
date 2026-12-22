import XCTest
@testable import WimmInfrastructure
@testable import WimmDomain

/// One note = one media, the name form: `{base}_Attach_*` files no sidecar
/// names. Duplicates go, a note without media takes its file, everything else
/// becomes a note of its own; dry-run first, idempotent, marks follow files.
final class AttachFileSplitTests: XCTestCase {
    private var library: URL!
    private var recordings: URL { library.appendingPathComponent("Recordings", isDirectory: true) }
    private var backup: URL { library.appendingPathComponent("repair-backups/test", isDirectory: true) }
    private var marks: AgentMarkStore { AgentMarkStore(directory: library.appendingPathComponent("AgentState")) }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        library = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("AttachFileSplit-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: recordings, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: library)
    }

    @discardableResult
    private func write(_ text: String, _ name: String) throws -> URL {
        let url = recordings.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func sidecar(_ base: String, _ json: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            .write(to: recordings.appendingPathComponent(base + ".meta.json"))
    }

    private func readJSON(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: recordings.appendingPathComponent(name)))
            as? [String: Any])
    }

    private func names() throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath: recordings.path)) }

    private func mark(_ source: String) -> AgentMarkStore.Mark {
        .init(status: .applied, source: source, markedAt: Date(timeIntervalSince1970: 1_800_000_000), noteId: "n",
              text: "t", analysis: "a")
    }

    private func split(apply: Bool = true) throws -> AttachFileSplit.Report {
        try AttachFileSplit.run(apply: apply, backupDirectory: apply ? backup : nil, library: library)
    }

    private func item(_ report: AttachFileSplit.Report, _ file: String) throws -> AttachFileSplit.Item {
        try XCTUnwrap(report.items.first { $0.file == file }, "\(report.items)")
    }

    /// The library shapes found on 2026-11-21, with invented content.
    private func makeLibrary() throws {
        // A PDF note with its byte-identical old copy.
        try write("%PDF-1 letter", "2021.09.21 Letter.pdf")
        try write("%PDF-1 letter", "2021.09.21 Letter_Attach_0.pdf")
        try sidecar("2021.09.21 Letter", ["document": ["text": "Letter"]])
        // An earlier split promoted the PDF's page preview; the PDF is the old form.
        try write("preview", "2024.02.24 Insurer.heic")
        try write("%PDF-1 four pages", "2024.02.24 Insurer_Attach_0.pdf")
        try sidecar("2024.02.24 Insurer", ["splitPromoted": ["source": "Recordings/2024.02.24 Insurer_Attach_0.heic",
                                                             "file": "2024.02.24 Insurer.heic"]])
        try marks.update(["2024.02.24 Insurer_Attach_0.heic": mark("S1")])
        // A text note whose only PDF is the old form.
        try write("Recognized letter text\n", "2024.02.27 Bill.txt")
        try write("%PDF-1 bill", "2024.02.27 Bill_Attach_0.pdf")
        try sidecar("2024.02.27 Bill", ["createdAt": "2026-02-03T07:21:53Z", "noteCard": ["refined_text": "Bill"]])
        // An audio note with a clipboard text, and a photo note with three equal pastes.
        try write("audio", "Wimm_2026-01-21_18-50-26.m4a")
        try write("Вставленный текст", "Wimm_2026-01-21_18-50-26_Attach_Clipboard.txt")
        try sidecar("Wimm_2026-01-21_18-50-26", ["document": ["text": "Вставленный текст"]])
        try write("png", "Wimm_2026-01-29_03-22-00.png")
        for id in ["A", "B", "C"] { try write("одна и та же вставка", "Wimm_2026-01-29_03-22-00_Attach_paste_\(id).txt") }
        try sidecar("Wimm_2026-01-29_03-22-00", [:])
        // A note that is only a sidecar: four equal texts stood for it; one is marked.
        for id in ["1007", "1009", "1173"] { try write("Atlas", "Wimm_2026-02-09_15-43-04_Attach_\(id)_Text.txt") }
        try sidecar("Wimm_2026-02-09_15-43-04", ["document": ["text": "Atlas"]])
        try marks.update(["Wimm_2026-02-09_15-43-04_Attach_1173_Text.txt": mark("S2")])
        // No sidecar: an exact copy of another note, and a unique file.
        try write("# Export\n", "Wimm_2026-02-01_04-41-42_1EEC79BA.md")
        try write("# Export\n", "live-rec-CEC0_Attach_1769917329200_0.md")
        try write("# Alone\n", "live-rec-FFFF_Attach_1_0.md")
        // A photo an older iPhone build kept beside its recording.
        try write("audio", "Wimm_2026-11-07_15-39-40_E5B62B2A.m4a")
        try write("photo", "Wimm_2026-11-07_15-39-40_E5B62B2A_Attach_AF9A.heic")
        try sidecar("Wimm_2026-11-07_15-39-40_E5B62B2A", ["origin": ["platform": "iPhone"]])
    }

    func testDryRunPlansEveryFileAndChangesNothing() throws {
        try makeLibrary()
        let before = try names()
        let report = try split(apply: false)
        XCTAssertEqual(try names(), before)
        XCTAssertEqual(report.items.count, 13)
        XCTAssertEqual(report.byAction, ["duplicate": 6, "promote": 2, "split": 4, "left": 1])
        XCTAssertEqual(try item(report, "2021.09.21 Letter_Attach_0.pdf").reason, "same as 2021.09.21 Letter.pdf")
        XCTAssertEqual(try item(report, "live-rec-CEC0_Attach_1769917329200_0.md").reason,
                       "same as Wimm_2026-02-01_04-41-42_1EEC79BA.md")
        XCTAssertEqual(try item(report, "live-rec-FFFF_Attach_1_0.md").reason, "no-parent")
        XCTAssertEqual(try item(report, "2024.02.24 Insurer_Attach_0.pdf").target, "Recordings/2024.02.24 Insurer.pdf")
        XCTAssertEqual(try item(report, "2024.02.27 Bill_Attach_0.pdf").link, "appended")
        XCTAssertEqual(try item(report, "Wimm_2026-01-21_18-50-26_Attach_Clipboard.txt").link, "non-text-parent")
        XCTAssertThrowsError(try AttachFileSplit.run(apply: true, backupDirectory: nil, library: library))
    }

    func testApplySplitsPromotesRemovesDuplicatesAndIsIdempotent() throws {
        try makeLibrary()
        let report = try split()
        XCTAssertEqual(report.failed, 0, "\(report.items.filter { $0.error != nil })")
        let after = try names()

        // Exact copies are in the backup, never just gone; the note keeps its file.
        XCTAssertFalse(after.contains("2021.09.21 Letter_Attach_0.pdf"))
        XCTAssertTrue(after.contains("2021.09.21 Letter.pdf"))
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("duplicates/2021.09.21 Letter_Attach_0.pdf").path))
        XCTAssertFalse(after.contains("live-rec-CEC0_Attach_1769917329200_0.md"))
        XCTAssertTrue(after.contains("live-rec-FFFF_Attach_1_0.md"), "unique, no parent: left")

        // The document takes its place back from its preview; the mark follows.
        XCTAssertEqual(try String(contentsOf: recordings.appendingPathComponent("2024.02.24 Insurer.pdf"), encoding: .utf8),
                       "%PDF-1 four pages")
        XCTAssertEqual(try marks.mark(forFile: "2024.02.24 Insurer.pdf")?.source, "S1")
        XCTAssertNil(try marks.mark(forFile: "2024.02.24 Insurer_Attach_0.heic"))

        // A sidecar-only note gets one file; its mark moves from the file that held it.
        XCTAssertEqual(try String(contentsOf: recordings.appendingPathComponent("Wimm_2026-02-09_15-43-04.txt"),
                                  encoding: .utf8), "Atlas")
        XCTAssertEqual(try marks.mark(forFile: "Wimm_2026-02-09_15-43-04.txt")?.source, "S2")
        XCTAssertNotNil(try readJSON("Wimm_2026-02-09_15-43-04.meta.json")["splitPromoted"])

        // Splits: a note of their own with `splitFrom`, linked from a text parent.
        let bill = try item(report, "2024.02.27 Bill_Attach_0.pdf")
        let billChild = try XCTUnwrap(bill.target.map { ($0 as NSString).lastPathComponent })
        XCTAssertTrue(billChild.hasPrefix("Wimm_2026-02-03_"), billChild) // the parent's createdAt + 1 s
        let childBase = (billChild as NSString).deletingPathExtension
        let splitFrom = try XCTUnwrap(try readJSON(childBase + ".meta.json")["splitFrom"] as? [String: Any])
        XCTAssertEqual(splitFrom["parentSidecar"] as? String, "2024.02.27 Bill.meta.json")
        XCTAssertEqual(splitFrom["tool"] as? String, "split-attach-files/1")
        XCTAssertEqual(try String(contentsOf: recordings.appendingPathComponent("2024.02.27 Bill.txt"), encoding: .utf8),
                       "Recognized letter text\n\n[[\(childBase)]]\n")
        XCTAssertEqual((try readJSON("2024.02.27 Bill.meta.json")["noteCard"] as? [String: Any])?["refined_text"] as? String,
                       "Bill\n\n[[\(childBase)]]\n")
        let photo = try item(report, "Wimm_2026-11-07_15-39-40_E5B62B2A_Attach_AF9A.heic")
        let photoChild = try XCTUnwrap(photo.target.map { ($0 as NSString).lastPathComponent })
        XCTAssertEqual(try String(contentsOf: recordings.appendingPathComponent(photoChild), encoding: .utf8), "photo")
        XCTAssertEqual((try readJSON((photoChild as NSString).deletingPathExtension + ".meta.json")["origin"]
            as? [String: Any])?["platform"] as? String, "iPhone")
        let pastes = report.items.filter { $0.file.hasPrefix("Wimm_2026-01-29_03-22-00_Attach_paste_") }
        XCTAssertEqual(pastes.map(\.action).sorted(), ["duplicate", "duplicate", "split"])

        // Only the unique orphan keeps the old form; a second run changes nothing.
        XCTAssertEqual(after.filter { $0.contains("_Attach_") }, ["live-rec-FFFF_Attach_1_0.md"])
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("2024.02.27 Bill.txt").path))
        let again = try split()
        XCTAssertEqual(again.byAction, ["left": 1])
        XCTAssertEqual(try names(), after)
    }

    /// A device that still holds the old form sends the file again after it
    /// was split here: the echo goes, the split note stays the only copy.
    func testInstalledAttachmentIsSplitAndItsEchoRemoved() throws {
        let primary = try write("audio", "Wimm_2026-03-02_10-00-00.m4a")
        try sidecar("Wimm_2026-03-02_10-00-00", ["recordingId": "R"])
        let incoming = try write("image", "Wimm_2026-03-02_10-00-00_Attach_photo.heic")
        let first = AttachFileSplit.splitInstalled([incoming], primary: primary, library: library)
        XCTAssertEqual(first.map(\.action), ["split"])
        XCTAssertFalse(fm.fileExists(atPath: incoming.path))
        let child = try XCTUnwrap(first.first?.target.map { recordings.appendingPathComponent(($0 as NSString).lastPathComponent) })
        XCTAssertTrue(fm.fileExists(atPath: child.path))

        try write("image", "Wimm_2026-03-02_10-00-00_Attach_photo.heic")
        let echo = AttachFileSplit.splitInstalled([incoming], primary: primary, library: library)
        XCTAssertEqual(echo.map(\.action), ["split"])
        XCTAssertEqual(echo.first?.target, first.first?.target)
        XCTAssertNil(echo.first?.error)
        XCTAssertFalse(fm.fileExists(atPath: incoming.path))
        XCTAssertEqual(try names().filter { $0.hasSuffix(".heic") }, [child.lastPathComponent])
        XCTAssertFalse(AttachFileSplit.hasFiles(library: library))
    }

    /// A differing file where the split note's file already is: a conflict,
    /// reported, nothing removed.
    func testDifferentFileAtTheTargetIsAConflict() throws {
        let primary = try write("audio", "Wimm_2026-03-02_10-00-00.m4a")
        try sidecar("Wimm_2026-03-02_10-00-00", [:])
        let incoming = try write("image", "Wimm_2026-03-02_10-00-00_Attach_photo.heic")
        let first = AttachFileSplit.splitInstalled([incoming], primary: primary, library: library)
        let target = try XCTUnwrap(first.first?.target.map { recordings.appendingPathComponent(($0 as NSString).lastPathComponent) })
        try write("another image", "Wimm_2026-03-02_10-00-00_Attach_photo.heic")
        let second = AttachFileSplit.splitInstalled([incoming], primary: primary, library: library)
        XCTAssertNotNil(second.first?.error)
        XCTAssertTrue(fm.fileExists(atPath: incoming.path))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "image")
    }

    /// A split that made another file the note's own left the mark on the old
    /// name (2026-11-21); the next run moves it to the note, never over a mark.
    func testMarkLeftOnGoneOldFormFileMovesToTheNote() throws {
        try write("heic", "Wimm_2026-01-15_19-58-30.heic")
        try sidecar("Wimm_2026-01-15_19-58-30", [:])
        try write("heic", "Wimm_2026-01-16_10-00-00.heic")
        try sidecar("Wimm_2026-01-16_10-00-00", [:])
        try marks.update(["Wimm_2026-01-15_19-58-30_Attach_0.heic": mark("S1"),
                          "Wimm_2026-01-16_10-00-00_Attach_0.heic": mark("S2"),
                          "Wimm_2026-01-16_10-00-00.heic": mark("S3")])

        let dry = try split(apply: false)
        XCTAssertEqual(dry.markMoves, [
            .init(from: "Wimm_2026-01-15_19-58-30_Attach_0.heic", to: "Wimm_2026-01-15_19-58-30.heic"),
            .init(from: "Wimm_2026-01-16_10-00-00_Attach_0.heic", reason: "Wimm_2026-01-16_10-00-00.heic already has a mark"),
        ])
        XCTAssertNotNil(try marks.mark(forFile: "Wimm_2026-01-15_19-58-30_Attach_0.heic"), "a dry run writes no marks")

        _ = try split()
        XCTAssertEqual(try marks.mark(forFile: "Wimm_2026-01-15_19-58-30.heic"), mark("S1"), "moved unchanged")
        XCTAssertNil(try marks.mark(forFile: "Wimm_2026-01-15_19-58-30_Attach_0.heic"))
        XCTAssertEqual(try marks.mark(forFile: "Wimm_2026-01-16_10-00-00.heic")?.source, "S3")
        XCTAssertEqual(try marks.mark(forFile: "Wimm_2026-01-16_10-00-00_Attach_0.heic")?.source, "S2")
        XCTAssertEqual(try split(apply: false).markMoves.compactMap(\.to), [])
    }
}
