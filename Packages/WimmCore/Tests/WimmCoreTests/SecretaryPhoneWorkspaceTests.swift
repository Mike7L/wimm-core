import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// The secretary on a phone: the Mac's workspace travels there as an archive, a pass
/// runs on the copy through the Claude API, and its result comes back to the Mac.
final class SecretaryPhoneWorkspaceTests: XCTestCase {
    private var mac: URL!
    private var phone: URL!
    private var macMarks: AgentMarkStore!
    private var phoneMarks: AgentMarkStore!
    private var workspaceCloud: MemoryTransport!
    private var resultCloud: MemoryTransport!
    private var session: URLSession!
    private var files: [URL] = []
    private let prices = PriceTable(version: "test", models: ["claude-haiku-5-5": ModelPrice(input: 1, output: 5)])

    private var document: URL { mac.appendingPathComponent("docs/me.md") }
    private var registry: URL { document.deletingPathExtension().appendingPathExtension("sources.json") }
    private var workspace: SecretaryWorkspace { SecretaryWorkspace(document: document)! }
    private var copy: SecretaryPhoneWorkspace {
        SecretaryPhoneWorkspace(root: phone.appendingPathComponent("SecretaryWorkspace"), marks: phoneMarks,
                                recordings: mac.appendingPathComponent("recordings"),
                                priceTable: phone.appendingPathComponent("config/model_prices.json"))
    }
    private var phoneDocument: URL { copy.root.appendingPathComponent("docs/me.md") }
    private var macSync: SecretaryWorkspaceSync {
        let document = document
        return SecretaryWorkspaceSync(workspaceTransport: workspaceCloud, resultTransport: resultCloud, role: .mac(document: { document }),
            marks: macMarks, directory: mac.appendingPathComponent("sync"), deviceID: "mac",
            priceTable: mac.appendingPathComponent("config/model_prices.json"), remoteCheckInterval: 0)
    }
    private var phoneSync: SecretaryWorkspaceSync {
        SecretaryWorkspaceSync(workspaceTransport: workspaceCloud, resultTransport: resultCloud, role: .phone(copy),
            marks: phoneMarks, directory: phone.appendingPathComponent("sync"), deviceID: "phone",
            priceTable: phone.appendingPathComponent("config/model_prices.json"), remoteCheckInterval: 0)
    }

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("secretary-phone-\(UUID().uuidString)")
        mac = base.appendingPathComponent("mac"); phone = base.appendingPathComponent("phone")
        for name in ["recordings", "docs", "secretary/protocol", "secretary/runs", "config"] {
            try FileManager.default.createDirectory(at: mac.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: phone, withIntermediateDirectories: true)
        macMarks = AgentMarkStore(directory: mac.appendingPathComponent("state"))
        phoneMarks = AgentMarkStore(directory: phone.appendingPathComponent("AgentState"))
        // The Rust core counts in one library: this phone's marks and the notes both devices have.
        try FileManager.default.createSymbolicLink(at: phone.appendingPathComponent("Recordings"), withDestinationURL: mac.appendingPathComponent("recordings"))
        workspaceCloud = MemoryTransport(); resultCloud = MemoryTransport()
        session = ClaudeFixtureProtocol.session()
        ClaudeFixtureProtocol.reset()
        try "# Документ\n\nСводка [S1].\n\n## Работа\n\n### Маяк\n\nСтарый факт: запуск 12 октября [S1].\n\n[S1]: ../recordings/n0.meta.json\n"
            .write(to: document, atomically: true, encoding: .utf8)
        try "Пиши только сказанное.".write(to: mac.appendingPathComponent("secretary/protocol/packet.md"), atomically: true, encoding: .utf8)
        try "Пиши только сказанное.".write(to: mac.appendingPathComponent(SecretaryPacket.editsPolicyPath), atomically: true, encoding: .utf8)
        try "## Открытые вопросы\n\nНет.\n".write(to: mac.appendingPathComponent("secretary/review_queue.md"), atomically: true, encoding: .utf8)
        try JSONEncoder().encode(prices).write(to: mac.appendingPathComponent("config/model_prices.json"))
        var rows: [[String: Any]] = []
        for i in 0..<2 {
            let file = try addNote(i, "Заметка \(i): Маяк, экспорт Markdown пока только план.")
            rows.append(["source_id": "S\(i + 1)", "path": "../recordings/\(file.lastPathComponent.replacingOccurrences(of: ".txt", with: ".meta.json"))",
                         "note_file": file.lastPathComponent, "status": "pending", "reason": "unread"])
        }
        try JSONSerialization.data(withJSONObject: ["sources": rows, "source_count": rows.count, "counts": ["pending": rows.count], "batches": []])
            .write(to: registry)
        // The Mac has a boundary of its own; no pass on the phone may move it.
        try macMarks.setPass(.init(asOf: Date(timeIntervalSince1970: 1_000), cursor: nil, comment: "mac", setAt: Date(timeIntervalSince1970: 1_000)))
    }

    override func tearDown() {
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: mac.deletingLastPathComponent())
    }

    @discardableResult
    private func addNote(_ index: Int, _ text: String) throws -> URL {
        let file = mac.appendingPathComponent("recordings/n\(index).txt")
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { $0["recordingId"] = "n\(index)"; return true }
        files.append(file)
        return file
    }

    private var library: RecallLibrary {
        RecallLibrary(files.enumerated().map { i, file in
            RecallNote(id: "n\(i)", date: Date(), kind: "text", title: nil, summary: nil, text: "cache", filePath: file.path, updated: Date())
        })
    }

    /// A reply that files S2 under «Маяк» and calls every other offered source a repeat.
    private func answerWithAnEdit(text: String = "Экспорт Markdown пока только план [S2].", source: String = "S2") {
        ClaudeFixtureProtocol.set { prompt in
            let section = prompt.components(separatedBy: "Раздел `").dropFirst()
                .first { $0.prefix(200).contains("Маяк") }?.prefix { $0 != "`" }.description ?? "missing"
            let others = ["S1", "S2", "S3", "S4"].filter { $0 != source && prompt.contains("конец источника \($0) ") }
            let reply: [String: Any] = ["summary": "экспорт",
                "edits": [["operation": "insert_under_heading", "section": section, "text": text, "sources": [source]]],
                "done_no_additions": others.map { ["source": $0, "reason": "повтор уже записанного про \($0)"] }]
            return String(decoding: try! JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
        }
    }

    private func pass() async throws -> SecretaryPhoneWorkspace.PassReport {
        let files = files, prices = prices
        return try await copy.runPass(sourceKB: 64,
            executor: ClaudeAPIExecutor(session: session, apiKey: "fixture-not-a-real-key", priceTable: { prices }),
            library: library, recordings: { files })
    }

    // MARK: - Archive

    func testArchiveRoundTripsAndIsTheSameForTheSameFiles() throws {
        let files = ["document.md": Data("текст".utf8), "runs/20261203-101500-ab12/run.json": Data("{}".utf8), "empty": Data()]
        let packed = try SecretaryArchive.pack(files)
        XCTAssertEqual(try SecretaryArchive.unpack(packed), files)
        XCTAssertEqual(try SecretaryArchive.pack(files), packed)
        XCTAssertThrowsError(try SecretaryArchive.pack(["../outside": Data()]))
        XCTAssertThrowsError(try SecretaryArchive.pack(["/absolute": Data()]))
        XCTAssertThrowsError(try SecretaryArchive.unpack(Data("not an archive".utf8)))
    }

    // MARK: - The whole loop

    func testPassOnThePhoneReachesTheMacAndThePhoneThenFollowsTheMac() async throws {
        await macSync.syncNow()
        let published = await workspaceCloud.publishes
        XCTAssertEqual(published, 1)
        await macSync.syncNow()
        let again = await workspaceCloud.publishes
        XCTAssertEqual(again, 1, "unchanged files are not sent again")

        await phoneSync.syncNow()
        XCTAssertEqual(try Data(contentsOf: phoneDocument), try Data(contentsOf: document))
        XCTAssertEqual(copy.status()?.unsentPasses, 0)
        XCTAssertEqual(try phoneMarks.pass()?.comment, "mac", "the copy starts from the Mac's marks")
        let core = try XCTUnwrap(RustCore(builtCoreFunctions(), base: phone))
        let waiting = try copy.pending(core: core)
        XCTAssertEqual(waiting?.pending, 2)
        XCTAssertNotNil(copy.estimate(pendingBytes: 1_000, model: "claude-haiku-5-5"), "the price table came with the workspace")

        answerWithAnEdit()
        let report = try await pass()
        XCTAssertTrue(report.committed, "\(report)")
        XCTAssertEqual(report.findings, [])
        XCTAssertEqual(report.used, ["S2"])
        XCTAssertEqual(report.reviewed, ["S1"])
        XCTAssertEqual(try XCTUnwrap(report.costUSD), 0.002, accuracy: 1e-9)
        XCTAssertEqual(copy.status()?.unsentPasses, 1)
        XCTAssertTrue(try XCTUnwrap(copy.aheadTexts()).document.contains("Экспорт Markdown пока только план [S2]."))
        XCTAssertFalse(try String(contentsOf: document, encoding: .utf8).contains("Экспорт Markdown"), "the Mac has nothing yet")

        // The Mac changes nothing meanwhile; an archive with other marks would still leave the copy alone.
        await phoneSync.syncNow()
        let sent = await resultCloud.publishes
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(copy.status()?.unsentPasses, 1, "the Mac has not installed the pass yet")

        let before = try Data(contentsOf: document)
        await macSync.syncNow()
        let installed = try String(contentsOf: document, encoding: .utf8)
        XCTAssertTrue(installed.contains("Экспорт Markdown пока только план [S2]."))
        XCTAssertEqual(try Data(contentsOf: document), try Data(contentsOf: phoneDocument))
        XCTAssertEqual(try Data(contentsOf: registry), try Data(contentsOf: SecretaryRegistry.url(document: phoneDocument)))
        XCTAssertEqual(try macMarks.mark(forFile: "n1.txt")?.status, .applied)
        XCTAssertEqual(try macMarks.mark(forFile: "n1.txt"), try phoneMarks.mark(forFile: "n1.txt"))
        XCTAssertEqual(try macMarks.pass()?.comment, "mac", "the phone's boundary never reaches the Mac")
        XCTAssertEqual(try macMarks.pass()?.asOf, Date(timeIntervalSince1970: 1_000))
        let backups = try FileManager.default.contentsOfDirectory(at: mac.appendingPathComponent("docs/.backups"), includingPropertiesForKeys: nil)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: backups[0]), before, "the document as it was is kept")
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            mac.appendingPathComponent("secretary/runs/\(report.runID)/run.json"))) as? [String: Any])
        XCTAssertEqual(record["executor"] as? String, "claude-api")
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.appendingPathComponent("secretary/runs/.lock").path))
        let republished = await workspaceCloud.publishes
        XCTAssertEqual(republished, 2, "the Mac publishes what it now holds")

        // The same result is looked at once.
        let fetchesBefore = await resultCloud.fetches
        await macSync.syncNow()
        let fetchesAfter = await resultCloud.fetches
        XCTAssertEqual(fetchesAfter, fetchesBefore)

        await phoneSync.syncNow()
        XCTAssertEqual(copy.status()?.unsentPasses, 0, "the Mac holds everything made here")
        XCTAssertNil(copy.aheadTexts())
        let resent = await resultCloud.publishes
        XCTAssertEqual(resent, 1)
        let left = try copy.pending(core: core)
        XCTAssertEqual(left?.pending, 0)
    }

    func testTwoPassesBeforeTheMacWakesAreInstalledTogether() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        answerWithAnEdit()
        _ = try await pass()
        await phoneSync.syncNow()
        try addNote(2, "Заметка 2: маяк покрасили в красный.")
        answerWithAnEdit(text: "Маяк покрасили в красный [S3].", source: "S3")
        let second = try await pass()
        XCTAssertTrue(second.committed, "\(second)")
        XCTAssertEqual(second.used, ["S3"])
        XCTAssertEqual(copy.status()?.unsentPasses, 2)
        await phoneSync.syncNow()
        let sent = await resultCloud.publishes
        XCTAssertEqual(sent, 2, "the second result replaces the first")

        await macSync.syncNow()
        let text = try String(contentsOf: document, encoding: .utf8)
        XCTAssertTrue(text.contains("Экспорт Markdown пока только план [S2]."))
        XCTAssertTrue(text.contains("Маяк покрасили в красный [S3]."))
        XCTAssertEqual(try macMarks.mark(forFile: "n2.txt")?.status, .applied)
        await phoneSync.syncNow()
        XCTAssertEqual(copy.status()?.unsentPasses, 0)
    }

    func testMacThatInstalledTheFirstPassTakesTheSecondOnTopOfIt() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        answerWithAnEdit()
        _ = try await pass()
        await phoneSync.syncNow()
        await macSync.syncNow() // Installs pass one and publishes; the phone has not looked yet.
        try addNote(2, "Заметка 2: маяк покрасили в красный.")
        answerWithAnEdit(text: "Маяк покрасили в красный [S3].", source: "S3")
        _ = try await pass()
        XCTAssertEqual(copy.status()?.unsentPasses, 2, "the copy does not know the Mac caught up")
        await phoneSync.syncNow()
        XCTAssertEqual(copy.status()?.unsentPasses, 2, "the Mac's archive is one of this copy's own versions: kept")
        await macSync.syncNow()
        XCTAssertTrue(try String(contentsOf: document, encoding: .utf8).contains("Маяк покрасили в красный [S3]."))
        await phoneSync.syncNow()
        XCTAssertEqual(copy.status()?.unsentPasses, 0)
    }

    // MARK: - The Mac moved on by itself

    func testMacThatChangedTheDocumentRefusesThePhonesPassAndThePhoneStartsOver() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        let received = try Data(contentsOf: phoneDocument)
        answerWithAnEdit()
        _ = try await pass()
        let made = try Data(contentsOf: phoneDocument)
        XCTAssertNotEqual(made, received)

        let own = try String(contentsOf: document, encoding: .utf8).replacingOccurrences(of: "Старый факт", with: "Проверенный факт")
        try own.write(to: document, atomically: true, encoding: .utf8)
        await phoneSync.syncNow()
        await macSync.syncNow()
        XCTAssertEqual(try String(contentsOf: document, encoding: .utf8), own, "nothing of the phone's result was written")
        XCTAssertNil(try macMarks.mark(forFile: "n1.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.appendingPathComponent("docs/.backups").path))

        await phoneSync.syncNow()
        XCTAssertEqual(copy.status()?.unsentPasses, 0)
        XCTAssertEqual(copy.status()?.droppedPasses, 1)
        XCTAssertEqual(try String(contentsOf: phoneDocument, encoding: .utf8), own)
        XCTAssertNil(try phoneMarks.mark(forFile: "n1.txt"), "the notes of the dropped pass wait again")
        let kept = try FileManager.default.contentsOfDirectory(at: copy.root.appendingPathComponent("docs/.backups"), includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(try kept.map { try Data(contentsOf: $0) }), [received, made],
                       "the document from before the pass and the dropped version stay on the phone as backups")
        let resent = await resultCloud.publishes
        XCTAssertEqual(resent, 1)
        copy.acknowledgeDroppedPasses()
        XCTAssertEqual(copy.status()?.droppedPasses, 0)
    }

    func testNewMarksOnTheMacDoNotReplaceACopyThatIsAhead() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        answerWithAnEdit()
        _ = try await pass()
        try macMarks.update(["other.txt": .init(status: .noise, source: nil, markedAt: Date(), noteId: "x", text: "t", analysis: "a")])
        await macSync.syncNow()
        let published = await workspaceCloud.publishes
        XCTAssertEqual(published, 2, "the marks are part of the archive")
        let verdict = try await phoneSync.exchangeNow()
        XCTAssertEqual(verdict, .ahead)
        XCTAssertEqual(copy.status()?.unsentPasses, 1)
        await macSync.syncNow()
        XCTAssertEqual(try macMarks.mark(forFile: "other.txt")?.status, .noise, "the Mac's own mark survives the install")
        XCTAssertEqual(try macMarks.mark(forFile: "n1.txt")?.status, .applied)
    }

    // MARK: - Refusals

    func testNoPassWithoutAWorkspaceOrWithOpenThreadsOnTheMac() async throws {
        do { _ = try await pass(); XCTFail("expected a refusal") } catch { XCTAssertEqual(error as? SecretaryPhoneWorkspace.Failure, .noWorkspace) }
        try await DocumentCommentStore(document: document).append(
            DocumentCommentRecord(id: "c-1", kind: .comment, doc: "docs/me.md", author: "owner", at: "t", text: "Почему так?", quote: "факт"))
        await macSync.syncNow()
        await phoneSync.syncNow()
        XCTAssertEqual(copy.status()?.openThreads, 1)
        do { _ = try await pass(); XCTFail("expected a refusal") } catch {
            XCTAssertEqual(error as? SecretaryPhoneWorkspace.Failure, .openThreads(1))
        }
        XCTAssertEqual(ClaudeFixtureProtocol.requestCount(), 0, "nothing was sent")
    }

    func testNothingWaitingSendsNothing() async throws {
        for file in ["n0.txt", "n1.txt"] {
            let url = mac.appendingPathComponent("recordings/\(file)")
            let fingerprint = NoteFingerprint.read(forRecordingURL: url)
            try macMarks.update([file: .init(status: .applied, source: nil, markedAt: Date(), noteId: file,
                                             text: fingerprint.text, analysis: fingerprint.analysis)])
        }
        await macSync.syncNow()
        await phoneSync.syncNow()
        do { _ = try await pass(); XCTFail("expected nothing to do") } catch { XCTAssertEqual(error as? SecretaryError, .nothingToDo) }
        XCTAssertEqual(ClaudeFixtureProtocol.requestCount(), 0)
        XCTAssertEqual(copy.status()?.unsentPasses, 0)
    }

    func testWorkspaceIsNotPublishedWhileARunHoldsIt() async throws {
        let lock = try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: "test")
        await macSync.syncNow()
        let held = await workspaceCloud.publishes
        XCTAssertEqual(held, 0)
        lock.release()
        await macSync.syncNow()
        let free = await workspaceCloud.publishes
        XCTAssertEqual(free, 1)
    }

    func testResultIsNotInstalledWhileARunHoldsTheWorkspaceAndIsTakenLater() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        answerWithAnEdit()
        _ = try await pass()
        await phoneSync.syncNow()
        let lock = try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: "test")
        await macSync.syncNow()
        XCTAssertFalse(try String(contentsOf: document, encoding: .utf8).contains("Экспорт Markdown"))
        lock.release()
        await macSync.syncNow()
        XCTAssertTrue(try String(contentsOf: document, encoding: .utf8).contains("Экспорт Markdown пока только план [S2]."))
    }

    func testUnreadableMarksOnEitherSideStopTheResultBeforeAnythingIsWritten() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        answerWithAnEdit()
        _ = try await pass()
        let made = try copy.resultArchive()
        let result = try XCTUnwrap(made)
        let bad = Data("{\"marks\":".utf8)
        let onMac = macMarks.directory.appendingPathComponent("marks.json")
        try bad.write(to: onMac, options: .atomic)
        let text = try Data(contentsOf: document), rows = try Data(contentsOf: registry)
        XCTAssertThrowsError(try SecretaryPhoneResult.install(archive: result.data, detail: result.detail,
                                                              workspace: workspace, marks: macMarks)) {
            XCTAssertTrue($0 is AgentMarkStore.Unreadable, "\($0)")
        }
        XCTAssertEqual(try Data(contentsOf: document), text)
        XCTAssertEqual(try Data(contentsOf: registry), rows)
        XCTAssertEqual(try Data(contentsOf: onMac), bad)

        try bad.write(to: phoneMarks.directory.appendingPathComponent("marks.json"), options: .atomic)
        XCTAssertThrowsError(try copy.resultArchive()) { XCTAssertTrue($0 is AgentMarkStore.Unreadable, "\($0)") }
    }

    func testMacKeepsTheGoodCloudCopyWhileItsMarksCannotBeRead() async throws {
        await macSync.syncNow()
        let file = macMarks.directory.appendingPathComponent("marks.json"), good = try Data(contentsOf: file)
        try Data("{\"marks\":".utf8).write(to: file, options: .atomic)
        await macSync.syncNow()
        let kept = await workspaceCloud.publishes
        XCTAssertEqual(kept, 1, "unreadable marks are not sent over the good copy")
        await phoneSync.syncNow()
        XCTAssertEqual(try phoneMarks.pass()?.comment, "mac")

        // A result from the phone waits, undownloaded, until the marks are back.
        answerWithAnEdit()
        _ = try await pass()
        await phoneSync.syncNow()
        await macSync.syncNow()
        let fetches = await resultCloud.fetches
        XCTAssertEqual(fetches, 0)
        try good.write(to: file, options: .atomic)
        await macSync.syncNow()
        XCTAssertTrue(try String(contentsOf: document, encoding: .utf8).contains("Экспорт Markdown пока только план [S2]."))
    }

    func testPhoneWithoutPassesTakesDamagedMarksFromTheMacAgain() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        for file in [phoneMarks.directory.appendingPathComponent("marks.json"), copy.root.appendingPathComponent("base-marks.json")] {
            let good = try Data(contentsOf: file)
            try Data("{\"marks\":".utf8).write(to: file, options: .atomic)
            let verdict = try await phoneSync.exchangeNow()
            XCTAssertEqual(verdict, .adopt)
            XCTAssertEqual(try Data(contentsOf: file), good, file.lastPathComponent)
        }
        let settled = try await phoneSync.exchangeNow()
        XCTAssertEqual(settled, .current)
    }

    func testUnreadableStateIsAConflictThatKeepsTheDocumentAndIsTold() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        answerWithAnEdit()
        _ = try await pass()
        let made = try Data(contentsOf: phoneDocument), bad = Data("{\"documentName\":".utf8)
        try bad.write(to: copy.root.appendingPathComponent("state.json"), options: .atomic)

        let verdict = try await phoneSync.exchangeNow()
        XCTAssertEqual(verdict, .conflict)
        XCTAssertEqual(try Data(contentsOf: phoneDocument), try Data(contentsOf: document))
        let backups = try FileManager.default.contentsOfDirectory(at: copy.root.appendingPathComponent("docs/.backups"), includingPropertiesForKeys: nil)
        XCTAssertTrue(try backups.contains { try Data(contentsOf: $0) == made }, "the unsent pass stays in a backup")
        let kept = try FileManager.default.contentsOfDirectory(at: copy.root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("state.json.unreadable-") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [bad])
        XCTAssertEqual(copy.status()?.stateLost, true)
        copy.acknowledgeDroppedPasses()
        XCTAssertEqual(copy.status()?.stateLost, false)
        let settled = try await phoneSync.exchangeNow()
        XCTAssertEqual(settled, .current)
    }

    func testPhoneWithDamagedMarksKeepsItsPassUntilTheMacMovesOn() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        answerWithAnEdit()
        _ = try await pass()
        try Data("{\"marks\":".utf8).write(to: phoneMarks.directory.appendingPathComponent("marks.json"), options: .atomic)
        do {
            _ = try await phoneSync.exchangeNow()
            XCTFail("expected the unsent pass to be reported")
        } catch { XCTAssertTrue(error is AgentMarkStore.Unreadable, "\(error)") }
        XCTAssertEqual(copy.status()?.unsentPasses, 1, "nothing is dropped while the Mac could still take it")
        XCTAssertThrowsError(try copy.pending(core: nil), "it must say that the marks cannot be read") {
            XCTAssertTrue($0 is AgentMarkStore.Unreadable, "\($0)")
        }

        let own = try String(contentsOf: document, encoding: .utf8).replacingOccurrences(of: "Старый факт", with: "Проверенный факт")
        try own.write(to: document, atomically: true, encoding: .utf8)
        await macSync.syncNow()
        await phoneSync.syncNow()
        XCTAssertEqual(copy.status()?.unsentPasses, 0)
        XCTAssertEqual(copy.status()?.droppedPasses, 1)
        XCTAssertEqual(try phoneMarks.pass()?.comment, "mac", "the Mac's copy brought readable marks")
    }

    func testPassIsNotPaidForWhenItsResultCouldNotBeSent() async throws {
        await macSync.syncNow()
        await phoneSync.syncNow()
        try FileManager.default.removeItem(at: copy.root.appendingPathComponent("base-marks.json"))
        answerWithAnEdit()
        do {
            _ = try await pass()
            XCTFail("expected the pass to refuse")
        } catch { XCTAssertTrue(error is SecretaryPhoneWorkspace.Failure, "\(error)") }
        XCTAssertEqual(ClaudeFixtureProtocol.requestCount(), 0)
    }

    func testDamagedResultIsRefusedBeforeAnythingIsWritten() async throws {
        await macSync.syncNow()
        let before = try Data(contentsOf: document)
        let base = try SecretaryWorkspaceVersion.read(workspace).id
        // A document that is not what the description says.
        let archive = try SecretaryArchive.pack(["document.md": Data("# Чужой текст\n".utf8), "registry.json": try Data(contentsOf: registry),
                                                 "marks-delta.json": Data("{}".utf8)])
        XCTAssertThrowsError(try SecretaryPhoneResult.install(archive: archive,
            detail: ["base": base, "chain": "0000", "runs": ""], workspace: workspace, marks: macMarks))
        XCTAssertEqual(try Data(contentsOf: document), before)
    }
}

/// One cloud record in memory.
actor MemoryTransport: PersonalDocumentSnapshotTransport {
    private var stored: (PersonalDocumentSnapshotInfo, Data)?
    private(set) var publishes = 0
    private(set) var fetches = 0

    func publish(_ info: PersonalDocumentSnapshotInfo, text: Data) async throws {
        stored = (info, text); publishes += 1
    }
    func fetchInfo() async throws -> PersonalDocumentSnapshotInfo? { stored?.0 }
    func fetchSnapshot() async throws -> (PersonalDocumentSnapshotInfo, Data)? { fetches += 1; return stored }
}
