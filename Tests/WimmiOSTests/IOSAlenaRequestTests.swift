import XCTest
import WimmInfrastructure

final class IOSAlenaRequestTests: XCTestCase {
    func testSharedStudioAddressRecognition() {
        XCTAssertEqual(AlenaRequest.typedCommand("Алёна, где заметка?"), "где заметка?")
        XCTAssertEqual(AlenaRequest.extract(from: "Эйалёна — приём"), "приём")
        XCTAssertNil(AlenaRequest.extract(from: "Расскажи об Алёне"))
        XCTAssertNil(AlenaRequest.extract(from: "Алёнка, приём"))
        XCTAssertEqual(AlenaRequest.typedCommand("Что Алёна умеет?"), "Что Алёна умеет?")
    }

    func testStoppedReplyKeepsOnlyTheHeardPart() {
        let reply = "Нашла запись от вторника. Там про ключи от гаража."
        XCTAssertEqual(AlenaRequest.heardPart(of: reply, utf16Offset: 25), "Нашла запись от вторника.")
        XCTAssertEqual(AlenaRequest.heardPart(of: reply, utf16Offset: 0), "")
        XCTAssertEqual(AlenaRequest.heardPart(of: reply, utf16Offset: 10_000), reply)
        XCTAssertEqual(AlenaRequest.heardPart(of: reply, utf16Offset: -3), "")
    }

    func testInterruptionNoteSaysWhatWasHeard() {
        XCTAssertTrue(AlenaRequest.interruptionNote(heard: "Нашла запись").contains("«Нашла запись»"))
        XCTAssertTrue(AlenaRequest.interruptionNote(heard: "").contains("до первых слов"))
    }

    func testLocalStopIsASeparateWord() {
        XCTAssertTrue(AlenaRequest.isStop("Алёна, хватит!"))
        XCTAssertFalse(AlenaRequest.isStop("автостоп"))
    }
}
