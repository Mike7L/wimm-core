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

    func testLocalStopIsASeparateWord() {
        XCTAssertTrue(AlenaRequest.isStop("Алёна, хватит!"))
        XCTAssertFalse(AlenaRequest.isStop("автостоп"))
    }
}
