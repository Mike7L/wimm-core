import XCTest
@testable import WimmStudio

final class ChatModelMenuTests: XCTestCase {
    func testDisplayNamesReadLikeAChatPicker() {
        XCTAssertEqual(ChatModelName.display("gemini-3.8-flash"), "Gemini 3.8 Flash")
        XCTAssertEqual(ChatModelName.display("gemini-flash-latest"), "Gemini Flash (последняя)")
        XCTAssertEqual(ChatModelName.display("gemini-3-flash-preview"), "Gemini 3 Flash (preview)")
        XCTAssertEqual(ChatModelName.display("gemini-flash-lite-latest"), "Gemini Flash Lite (последняя)")
        XCTAssertEqual(ChatModelName.display("other/model"), "other/model")
    }

    func testQuickListStartsWithTheCurrentModelWithoutRepeats() {
        let list = ChatModelName.quickList(current: "gemini-flash-latest")
        XCTAssertEqual(list.first, "gemini-flash-latest")
        XCTAssertEqual(list.count, Set(list).count)
    }

    func testEachConversationKeepsItsOwnLevel() {
        let defaults = UserDefaults.standard
        let saved = ChatThinking.Role.allKeys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(ChatThinking.Role.allKeys, saved) { defaults.set(value, forKey: key) } }
        ChatThinking.Role.allKeys.forEach { defaults.removeObject(forKey: $0) }

        XCTAssertEqual(ChatThinking.current(for: .vik), .low)
        XCTAssertEqual(ChatThinking.current(for: .shoulders), .off)
        ChatThinking.set(.medium, for: .vik)
        XCTAssertEqual(ChatThinking.current(for: .vik), .medium)
        XCTAssertEqual(ChatThinking.current(for: .shoulders), .off)
    }
}

private extension ChatThinking.Role {
    static let allKeys = [ChatThinking.Role.vik.defaultsKey, ChatThinking.Role.shoulders.defaultsKey]
}
