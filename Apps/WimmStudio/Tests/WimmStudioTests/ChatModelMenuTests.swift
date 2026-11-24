import XCTest
import WimmInfrastructure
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

    func testVikModelFallsBackToConversationModelAndOverridesIndependently() {
        let stores = [SharedUserDefaults.store, UserDefaults.standard]
        let keys = [DefaultsKey.conversationModel, DefaultsKey.vikModel]
        let saved = stores.map { store in keys.map { store.object(forKey: $0) } }
        defer {
            for (store, values) in zip(stores, saved) {
                for (key, value) in zip(keys, values) {
                    if let value { store.set(value, forKey: key) } else { store.removeObject(forKey: key) }
                }
            }
        }
        for store in stores { keys.forEach { store.removeObject(forKey: $0) } }

        XCTAssertTrue(ModelSelection.setConversationModel("gemini-flash-latest"))
        XCTAssertEqual(ModelSelection.vikModel, "gemini-flash-latest")

        XCTAssertFalse(ModelSelection.setVikModel("openai/gpt-4o"))
        XCTAssertEqual(ModelSelection.vikModel, "gemini-flash-latest")

        XCTAssertTrue(ChatThinking.Role.vik.setModel("gemini-pro-latest"))
        XCTAssertEqual(ChatThinking.Role.vik.currentModel, "gemini-pro-latest")
        XCTAssertEqual(ChatThinking.Role.shoulders.currentModel, "gemini-flash-latest")
    }

    @MainActor
    func testVikVoiceSpeedClampsAndDisplayNameLabelsGender() {
        let defaults = UserDefaults.standard
        let savedSpeed = defaults.object(forKey: VikVoice.speedKey)
        defer {
            if let savedSpeed { defaults.set(savedSpeed, forKey: VikVoice.speedKey) }
            else { defaults.removeObject(forKey: VikVoice.speedKey) }
        }
        defaults.removeObject(forKey: VikVoice.speedKey)

        XCTAssertEqual(VikVoice.speed, VikVoice.defaultSpeed, accuracy: 0.001)
        VikVoice.speed = 3.0
        XCTAssertEqual(VikVoice.speed, VikVoice.speedRange.upperBound, accuracy: 0.001)
        VikVoice.speed = 0.1
        XCTAssertEqual(VikVoice.speed, VikVoice.speedRange.lowerBound, accuracy: 0.001)

        XCTAssertEqual(VikVoice.displayName(for: "F4"), "Supertonic F4 · женский")
        XCTAssertEqual(VikVoice.displayName(for: "M5"), "Supertonic M5 · мужской")
        XCTAssertTrue(VikVoice.displayName(for: VikVoiceKind.teraID).hasPrefix("TeraTTSv2 ru_f2"))
        XCTAssertTrue(VikVoice.displayName(for: "tera:ru_m1").hasPrefix("TeraTTSv2 ru_m1"))
        XCTAssertEqual(VikVoice.displayName(for: VikVoiceKind.systemAutoID), "Системный (лучший)")

        XCTAssertEqual(VikVoiceKind.parse(VikVoiceKind.teraID), .tera(.ruF2))
        XCTAssertEqual(VikVoiceKind.parse("tera:ru_f1"), .tera(.ruF1))
        XCTAssertEqual(VikVoiceKind.parse("tera:ru_m1"), .tera(.ruM1))
        XCTAssertEqual(VikVoiceKind.parse("tera:ru_m5"), .tera(.ruM5))
        XCTAssertEqual(VikVoiceKind.parse("F4"), .supertonic("F4"))
        XCTAssertEqual(VikVoiceKind.parse("supertonic:M5"), .supertonic("M5"))
        XCTAssertEqual(VikVoiceKind.parse(VikVoiceKind.systemAutoID), .system(identifier: nil))
        XCTAssertEqual(VikVoiceKind.parse("system:com.apple.voice.enhanced.ru-RU.Milena"),
                       .system(identifier: "com.apple.voice.enhanced.ru-RU.Milena"))
        XCTAssertEqual(VikVoiceKind.parse("unknown-voice"), .supertonic("F4"))
    }
}

private extension ChatThinking.Role {
    static let allKeys = [ChatThinking.Role.vik.defaultsKey, ChatThinking.Role.shoulders.defaultsKey]
}
