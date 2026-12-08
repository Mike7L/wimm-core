import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class PersonalDocumentSyncTests: XCTestCase {
    private actor FakeCloud: PersonalDocumentSnapshotTransport {
        var info: PersonalDocumentSnapshotInfo?
        var text: Data?
        var publishes = 0
        var snapshotFetches = 0

        func publish(_ info: PersonalDocumentSnapshotInfo, text: Data) async throws {
            self.info = info
            self.text = text
            publishes += 1
        }

        func fetchInfo() async throws -> PersonalDocumentSnapshotInfo? { info }

        func fetchSnapshot() async throws -> (PersonalDocumentSnapshotInfo, Data)? {
            snapshotFetches += 1
            guard let info, let text else { return nil }
            return (info, text)
        }

        func corrupt() { text = Data("tampered".utf8) }
    }

    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-document-sync-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeDocument(_ text: String) throws -> URL {
        let url = root.appendingPathComponent("me.md")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func publisher(_ cloud: FakeCloud, source: URL, cache: String = "mac") -> PersonalDocumentSync {
        PersonalDocumentSync(
            transport: cloud, role: .publisher(source: { source }),
            cache: PersonalDocumentSnapshotCache(directory: root.appendingPathComponent(cache)),
            deviceID: "mac-test"
        )
    }

    private func reader(_ cloud: FakeCloud) -> PersonalDocumentSync {
        PersonalDocumentSync(
            transport: cloud, role: .reader,
            cache: PersonalDocumentSnapshotCache(directory: root.appendingPathComponent("phone")),
            deviceID: "phone-test"
        )
    }

    func testPublishesOnlyWhenTheTextChanges() async throws {
        let cloud = FakeCloud()
        let url = try makeDocument("# Я\n\nПервый абзац [S1].\n")
        let mac = publisher(cloud, source: url)

        let first = try await mac.publishIfChanged()
        let second = try await mac.publishIfChanged()
        XCTAssertTrue(first)
        XCTAssertFalse(second)

        try Data("# Я\n\nВторой абзац [S2].\n".utf8).write(to: url)
        let third = try await mac.publishIfChanged()
        XCTAssertTrue(third)
        let publishes = await cloud.publishes
        let info = await cloud.info
        XCTAssertEqual(publishes, 2)
        XCTAssertEqual(info?.fileName, "me.md")
        XCTAssertEqual(info?.originDeviceId, "mac-test")
    }

    /// An unchanged file (same stamp) whose text is the published one is not
    /// read again; a changed file, or a lost published record, is.
    func testUnchangedDocumentIsNotReadAgain() async throws {
        let cloud = FakeCloud()
        let url = try makeDocument("# Я\n\nПервый абзац [S1].\n")
        let mac = publisher(cloud, source: url)

        let first = try await mac.publishIfChanged()
        XCTAssertTrue(first)
        var reads = await mac.contentReads
        XCTAssertEqual(reads, 1)

        let second = try await mac.publishIfChanged()
        XCTAssertFalse(second)
        reads = await mac.contentReads
        XCTAssertEqual(reads, 1, "same stamp, published text: no read")

        // Changed in place (same inode): its stamp moves, so it is read.
        try Data("# Я\n\nДругой абзац, длиннее [S2].\n".utf8).write(to: url)
        let third = try await mac.publishIfChanged()
        XCTAssertTrue(third)
        reads = await mac.contentReads
        XCTAssertEqual(reads, 2)

        // The published record is gone: read again, ask the cloud, send nothing.
        try FileManager.default.removeItem(at: root.appendingPathComponent("mac/published.json"))
        let fourth = try await mac.publishIfChanged()
        XCTAssertFalse(fourth)
        reads = await mac.contentReads
        XCTAssertEqual(reads, 3)
        let publishes = await cloud.publishes
        XCTAssertEqual(publishes, 2)

        // A fresh process (new actor) always reads once.
        let restarted = publisher(cloud, source: url)
        _ = try await restarted.publishIfChanged()
        let restartedReads = await restarted.contentReads
        XCTAssertEqual(restartedReads, 1)
    }

    /// A Mac with no record of its last publish (fresh install, cleared
    /// library) asks the cloud before sending the same text again.
    func testDoesNotRepublishWhatTheCloudAlreadyHolds() async throws {
        let cloud = FakeCloud()
        let url = try makeDocument("# Я\n")
        _ = try await publisher(cloud, source: url, cache: "first").publishIfChanged()

        let again = try await publisher(cloud, source: url, cache: "second").publishIfChanged()
        XCTAssertFalse(again)
        let publishes = await cloud.publishes
        XCTAssertEqual(publishes, 1)
    }

    func testReaderKeepsTheLatestCopyAndSkipsAnUnchangedOne() async throws {
        let cloud = FakeCloud()
        let url = try makeDocument("# Я\n\nТекст.\n")
        let mac = publisher(cloud, source: url)
        let phone = reader(cloud)

        let empty = try await phone.refresh()
        XCTAssertFalse(empty)
        XCTAssertNil(phone.cache.load())

        _ = try await mac.publishIfChanged()
        let arrived = try await phone.refresh()
        XCTAssertTrue(arrived)
        XCTAssertEqual(phone.cache.load()?.text, "# Я\n\nТекст.\n")

        let unchanged = try await phone.refresh()
        XCTAssertFalse(unchanged)
        let fetches = await cloud.snapshotFetches
        XCTAssertEqual(fetches, 1, "an unchanged document must not download its text again")
    }

    /// An unchanged copy is checked by its size, not read and hashed again; a
    /// copy that lost its text (or part of it) is fetched again.
    func testReaderFetchesAgainWhenItsCopyLostItsText() async throws {
        let cloud = FakeCloud()
        _ = try await publisher(cloud, source: try makeDocument("# Я\n\nТекст.\n")).publishIfChanged()
        let phone = reader(cloud)
        _ = try await phone.refresh()

        let text = root.appendingPathComponent("phone").appendingPathComponent("snapshot.md")
        try Data("# Я".utf8).write(to: text)
        let fetchedAgain = try await phone.refresh()
        XCTAssertTrue(fetchedAgain)
        XCTAssertEqual(phone.cache.load()?.text, "# Я\n\nТекст.\n")

        try FileManager.default.removeItem(at: text)
        let fetchedOnceMore = try await phone.refresh()
        XCTAssertTrue(fetchedOnceMore)
        let unchanged = try await phone.refresh()
        XCTAssertFalse(unchanged)
        let fetches = await cloud.snapshotFetches
        XCTAssertEqual(fetches, 3)
    }

    func testReaderRejectsTextThatDoesNotMatchItsHash() async throws {
        let cloud = FakeCloud()
        _ = try await publisher(cloud, source: try makeDocument("# Я\n")).publishIfChanged()
        await cloud.corrupt()

        let phone = reader(cloud)
        do {
            _ = try await phone.refresh()
            XCTFail("a corrupted copy must not be stored")
        } catch {}
        XCTAssertNil(phone.cache.load())
    }

    func testPublisherWithoutADocumentDoesNothing() async throws {
        let cloud = FakeCloud()
        let mac = PersonalDocumentSync(
            transport: cloud, role: .publisher(source: { nil }),
            cache: PersonalDocumentSnapshotCache(directory: root), deviceID: "mac-test"
        )
        let published = try await mac.publishIfChanged()
        XCTAssertFalse(published)
        let publishes = await cloud.publishes
        XCTAssertEqual(publishes, 0)
    }

    func testReviewQueueTravelsOnItsOwnChannel() async throws {
        let cloud = FakeCloud()
        let queue = root.appendingPathComponent("review_queue.md")
        try Data("## Открытые вопросы\n\n- Q1. Да?\n".utf8).write(to: queue)
        let cache = PersonalDocumentSnapshotCache(directory: root.appendingPathComponent("shared"), name: "review_queue")
        let mac = PersonalDocumentSync(transport: cloud, role: .publisher(source: { queue }), channel: .reviewQueue,
                                       cache: cache, deviceID: "mac-test")
        let published = try await mac.publishIfChanged()
        XCTAssertTrue(published)
        let info = await cloud.info
        XCTAssertEqual(info?.kind, "reviewQueue")

        // A document reader on the same record refuses a queue copy.
        let documentReader = reader(cloud)
        let tookIt = try await documentReader.refresh()
        XCTAssertFalse(tookIt)

        let phoneDir = root.appendingPathComponent("phone-queue")
        let phone = PersonalDocumentSync(transport: cloud, role: .reader, channel: .reviewQueue,
                                         cache: PersonalDocumentSnapshotCache(directory: phoneDir, name: "review_queue"),
                                         deviceID: "phone-test")
        let fetched = try await phone.refresh()
        XCTAssertTrue(fetched)
        XCTAssertEqual(phone.cache.load()?.text, "## Открытые вопросы\n\n- Q1. Да?\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: phoneDir.appendingPathComponent("review_queue.md").path))
        XCTAssertNil(PersonalDocumentSnapshotCache(directory: phoneDir).load(), "the document cache stays separate")
    }

    func testInfoRoundTripsThroughTheSyncCoders() throws {
        let info = PersonalDocumentSnapshotInfo(
            sha256: "abc", byteCount: 3, fileName: "me.md",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000), originDeviceId: "mac"
        )
        let data = try JSONEncoder.wimmSyncEncoder.encode(info)
        let decoded = try JSONDecoder.wimmSyncDecoder.decode(PersonalDocumentSnapshotInfo.self, from: data)
        XCTAssertEqual(decoded, info)
        XCTAssertEqual(decoded.kind, PersonalDocumentSnapshotInfo.kind)
    }
}
