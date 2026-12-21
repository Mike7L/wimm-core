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

    func testHerOwnEchoIsNotABargeIn() {
        let reply = "Твоя машина — Тойота RAV4 две тысячи десятого года."
        XCTAssertFalse(AlenaRequest.isBargeIn(heard: "твоя машина тойота", reply: reply))
        XCTAssertFalse(AlenaRequest.isBargeIn(heard: "машина ну", reply: reply))
        XCTAssertTrue(AlenaRequest.isBargeIn(heard: "стоп", reply: reply))
        XCTAssertTrue(AlenaRequest.isBargeIn(heard: "Алёна", reply: reply))
        XCTAssertTrue(AlenaRequest.isBargeIn(heard: "а какой пробег", reply: reply))
    }

    func testEchoWordsAreDroppedFromTheTranscript() {
        XCTAssertEqual(AlenaRequest.dropping(words: 2, from: "твоя машина, а какой пробег?"), "а какой пробег?")
        XCTAssertEqual(AlenaRequest.dropping(words: 0, from: " а какой "), "а какой")
        XCTAssertEqual(AlenaRequest.dropping(words: 5, from: "твоя машина"), "")
    }

    func testSourceReferencesAreNotSpoken() {
        XCTAssertEqual(AlenaRequest.spoken("Тойота RAV4 [N:ab12cd], сняли с учёта [b12]."),
                       "Тойота RAV4, сняли с учёта.")
        XCTAssertEqual(AlenaRequest.spoken("**Тойота**"), "Тойота")
    }

    func testLocalStopIsASeparateWord() {
        XCTAssertTrue(AlenaRequest.isStop("Алёна, хватит!"))
        XCTAssertFalse(AlenaRequest.isStop("автостоп"))
    }
}
