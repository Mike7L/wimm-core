import XCTest
@testable import WimmSecretary

final class SecretaryReviewQueueTests: XCTestCase {
    func testOneTapAnswerNamesTheOption() {
        XCTAssertEqual(SecretaryReviewQueue.answerText(for: .init(key: "b", label: "Перенести в «Друзья»")),
                       "вариант b: Перенести в «Друзья»")
    }

    func testAnOldSavedQuestionStillDecodes() throws {
        let old = try JSONDecoder().decode(SecretaryReviewQueue.Question.self,
                                           from: Data(#"{"number":2,"text":"Когда?","sources":["S1"]}"#.utf8))
        XCTAssertEqual(old, .init(number: 2, text: "Когда?", sources: ["S1"]))
    }
}
