import XCTest
@testable import WimmInfrastructure
@testable import WimmDomain

/// One note = one media, the shared-base form: `Offer.pdf` + `Offer.docx` with
/// one `Offer.meta.json`. The file the sidecar describes keeps it, the other
/// becomes a note of its own; dry-run first, idempotent, the mark follows the
/// shown file. Names and texts are invented.
final class SameBaseSplitTests: XCTestCase {
    private var library: URL!
    private var recordings: URL { library.appendingPathComponent("Recordings", isDirectory: true) }
    private var backup: URL { library.appendingPathComponent("repair-backups/test", isDirectory: true) }
    private var marks: AgentMarkStore { AgentMarkStore(directory: library.appendingPathComponent("AgentState")) }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        library = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("SameBaseSplit-\(UUID().uuidString)", isDirectory: true)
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

    private func mark(_ source: String, _ status: AgentMarkStore.Mark.Status = .applied) -> AgentMarkStore.Mark {
        .init(status: status, source: source, markedAt: Date(timeIntervalSince1970: 1_800_000_000), noteId: "n",
              text: "t", analysis: "a")
    }

    private func ledger(_ entries: [String: String]) throws {
        let folder = library.appendingPathComponent("sync", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let json: [String: Any] = ["entries": entries.mapValues { ["localRelativePath": "Recordings/" + $0] }]
        try JSONSerialization.data(withJSONObject: json).write(to: folder.appendingPathComponent("state.json"))
    }

    private func split(apply: Bool = true) throws -> SameBaseSplit.Report {
        try SameBaseSplit.run(apply: apply, backupDirectory: apply ? backup : nil, library: library)
    }

    private func item(_ report: SameBaseSplit.Report, _ file: String) throws -> SameBaseSplit.Item {
        try XCTUnwrap(report.items.first { $0.file == file }, "\(report.items)")
    }

    private func shown() async -> [String] {
        await FileRepository(directory: recordings).recordings().map(\.lastPathComponent)
    }

    /// The shapes found in a real library on 2026-11-24, with invented content.
    private func makeLibrary() throws {
        // The sidecar was made for the PDF (sourcePath); the list shows the docx.
        try write("%PDF-1 offer", "Offer.pdf")
        try write("PK docx offer", "Offer.docx")
        try write("preview", "Offer.heic")
        try sidecar("Offer", ["recordingId": "11111111-1111-4111-8111-111111111111", "schema": 3,
                              "sourcePath": "/Users/test/Docs/Old/Offer.pdf",
                              "document": ["text": "Offer text from the PDF"]])
        // No usable sourcePath: the ledger names the file the sidecar went up as.
        try write("PK docx cv", "Resume.docx")
        try write("binary doc cv", "Resume.doc")
        try sidecar("Resume", ["syncId": "22222222-2222-4222-8222-222222222222",
                               "document": ["text": "CV text from the docx"]])
        try ledger(["22222222-2222-4222-8222-222222222222": "Resume.docx"])
        // A JPEG also saved under a .pdf name: the same bytes.
        try write("JFIF photo", "Photo 01.jpeg")
        try write("JFIF photo", "Photo 01.pdf")
        try sidecar("Photo 01", ["sourcePath": "/Users/test/Downloads/Photo 01.jpeg"])
        // A recording with a legacy JPEG screenshot: one note, left alone.
        try write("aac", "Wimm_2026-01-02_03-04-05.m4a")
        try write("aac small", "Wimm_2026-01-02_03-04-05_micro.m4a")
        try write("JFIF screen", "Wimm_2026-01-02_03-04-05.jpeg")
        try sidecar("Wimm_2026-01-02_03-04-05", ["transcription": ["provider": "parakeet", "transcript": "hello"]])
        // A single note with its preview and screens: not a pair.
        try write("%PDF-1 bill", "Bill.pdf")
        try write("preview", "Bill.heic")
        try write("screen", "Bill_screen1.heic")
        try sidecar("Bill", ["sourcePath": "/Users/test/Bill.pdf"])
    }

    func testDryRunListsPairsAndChangesNothing() throws {
        try makeLibrary()
        try marks.update(["Offer.docx": mark("S1")])
        let before = try names()
        let sidecarBefore = try Data(contentsOf: recordings.appendingPathComponent("Offer.meta.json"))

        let report = try split(apply: false)

        XCTAssertTrue(report.dryRun)
        XCTAssertEqual(try names(), before)
        XCTAssertEqual(try Data(contentsOf: recordings.appendingPathComponent("Offer.meta.json")), sidecarBefore)
        XCTAssertNotNil(marks.marks()["Offer.docx"])
        XCTAssertEqual(Set(report.items.map(\.file)),
                       ["Offer.docx", "Resume.doc", "Photo 01.pdf", "Wimm_2026-01-02_03-04-05.jpeg"])
        XCTAssertEqual(report.byAction, ["split": 2, "duplicate": 1, "left": 1])

        let offer = try item(report, "Offer.docx")
        XCTAssertEqual(offer.action, "split")
        XCTAssertEqual(offer.owner, "Offer.pdf")
        XCTAssertEqual(offer.ownerBy, "sourcePath")
        XCTAssertEqual(offer.target, "Offer_docx.docx")
        XCTAssertEqual(offer.shownBefore, "Offer.docx")
        XCTAssertEqual(offer.shownAfter, "Offer.pdf")
        XCTAssertEqual(offer.markMoved, "Offer.docx → Offer.pdf")

        let resume = try item(report, "Resume.doc")
        XCTAssertEqual(resume.owner, "Resume.docx")
        XCTAssertEqual(resume.ownerBy, "ledger")
        XCTAssertEqual(resume.target, "Resume_doc.doc")

        XCTAssertEqual(try item(report, "Photo 01.pdf").action, "duplicate")
        let screen = try item(report, "Wimm_2026-01-02_03-04-05.jpeg")
        XCTAssertEqual(screen.action, "left")
        XCTAssertEqual(screen.reason, "screenshot")
        XCTAssertEqual(screen.ownerBy, "recording")
    }

    func testApplyGivesEachFileItsOwnNote() async throws {
        try makeLibrary()
        try marks.update(["Offer.docx": mark("S1"), "Resume.docx": mark("S2", .noise)])
        let parentBefore = try Data(contentsOf: recordings.appendingPathComponent("Offer.meta.json"))
        let hiddenBefore = await shown()
        XCTAssertTrue(hiddenBefore.contains("Offer.docx"))
        XCTAssertFalse(hiddenBefore.contains("Offer.pdf"))

        let report = try split()

        XCTAssertEqual(report.failed, 0, "\(report.items)")
        let listed = await shown()
        for name in ["Offer.pdf", "Offer_docx.docx", "Resume.docx", "Resume_doc.doc", "Photo 01.jpeg",
                     "Wimm_2026-01-02_03-04-05.m4a", "Bill.pdf"] {
            XCTAssertTrue(listed.contains(name), "\(name) not in \(listed)")
        }
        XCTAssertFalse(listed.contains("Photo 01.pdf"))
        // The parent sidecar is untouched and backed up.
        XCTAssertEqual(try Data(contentsOf: recordings.appendingPathComponent("Offer.meta.json")), parentBefore)
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("Offer.meta.json").path))
        // The duplicate went into the backup, not away.
        XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("duplicates/Photo 01.pdf"), encoding: .utf8),
                       "JFIF photo")
        // The screenshot stays with its recording.
        XCTAssertTrue(fm.fileExists(atPath: recordings.appendingPathComponent("Wimm_2026-01-02_03-04-05.jpeg").path))

        let child = try readJSON("Offer_docx.meta.json")
        XCTAssertEqual(child["schema"] as? Int, 3)
        XCTAssertNotNil(child[RecordingIdentity.metadataKey] as? String)
        XCTAssertNotEqual(child[RecordingIdentity.metadataKey] as? String, "11111111-1111-4111-8111-111111111111")
        XCTAssertNil(child["document"], "the split note's text was never read; backfill extracts it")
        XCTAssertNil(child["syncId"], "sync gives it a new id")
        XCTAssertNil(child[AttachmentSplitMigration.splitFromKey])
        let info = try XCTUnwrap(child[SameBaseSplit.splitKey] as? [String: Any])
        XCTAssertEqual(info["parentSidecar"] as? String, "Offer.meta.json")
        XCTAssertEqual(info["source"] as? String, "Recordings/Offer.docx")
        XCTAssertEqual(try String(contentsOf: recordings.appendingPathComponent("Offer_docx.docx"), encoding: .utf8),
                       "PK docx offer")

        // The mark that judged the sidecar's text follows the file now shown;
        // a mark already on the owner stays, the split notes are unmarked.
        let after = marks.marks()
        XCTAssertNil(after["Offer.docx"])
        XCTAssertEqual(after["Offer.pdf"]?.source, "S1")
        XCTAssertEqual(after["Resume.docx"]?.source, "S2")
        XCTAssertNil(after["Offer_docx.docx"])
        XCTAssertNil(after["Resume_doc.doc"])
        XCTAssertNil(try item(report, "Resume.doc").markMoved)

        // A second run finds nothing left.
        let again = try split()
        XCTAssertEqual(again.items.filter { $0.action != "left" }, [])
        // Mark inheritance never treats the split note as an attachment child.
        let inherited = try SplitMarkInheritance.run(library: library, apply: false)
        XCTAssertTrue(inherited.items.isEmpty, "\(inherited.items)")
    }

    func testLeavesWhatItCannotDecide() throws {
        // No sidecar at all.
        try write("%PDF-1 a", "Loose.pdf")
        try write("PK a", "Loose.docx")
        // A sidecar that names neither file.
        try write("%PDF-1 b", "Unknown.pdf")
        try write("PK b", "Unknown.docx")
        try sidecar("Unknown", ["document": ["text": "?"]])
        // The target name is taken by a note of its own.
        try write("%PDF-1 c", "Taken.pdf")
        try write("PK c", "Taken.docx")
        try sidecar("Taken", ["sourcePath": "/x/Taken.pdf"])
        try write("PK other", "Taken_docx.docx")
        let before = try names()

        let report = try split()

        XCTAssertEqual(try names(), before)
        XCTAssertEqual(report.byAction, ["left": 5])
        XCTAssertEqual(Set(report.items.filter { $0.base == "Loose" }.map(\.reason)), ["no sidecar"])
        XCTAssertEqual(Set(report.items.filter { $0.base == "Unknown" }.map(\.reason)), ["owner unknown"])
        XCTAssertEqual(try item(report, "Taken.docx").reason, "target exists")
    }

    func testResumesAfterAStopBeforeTheMove() throws {
        try write("%PDF-1 offer", "Offer.pdf")
        try write("PK docx offer", "Offer.docx")
        try sidecar("Offer", ["sourcePath": "/x/Offer.pdf"])
        // An earlier run wrote the new sidecar and stopped.
        try sidecar("Offer_docx", [SameBaseSplit.splitKey: ["source": "Recordings/Offer.docx"]])

        let report = try split()

        XCTAssertEqual(try item(report, "Offer.docx").action, "split")
        XCTAssertEqual(report.failed, 0, "\(report.items)")
        XCTAssertTrue(fm.fileExists(atPath: recordings.appendingPathComponent("Offer_docx.docx").path))
        XCTAssertFalse(fm.fileExists(atPath: recordings.appendingPathComponent("Offer.docx").path))
    }

    func testApplyNeedsABackup() throws {
        XCTAssertThrowsError(try SameBaseSplit.run(apply: true, backupDirectory: nil, library: library))
    }
}
