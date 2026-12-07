import XCTest
@testable import WimmDocumentUI

/// The Apple voices are asked from the system once, and never by a picker that defers.
@MainActor
final class SystemVoiceCatalogTests: XCTestCase {
    private final class Asked { var prefixes: [String] = [] }

    private let milena = DocumentSpeechVoiceChoice(id: "voice.milena", name: "Milena", language: "ru-RU", quality: 2)

    private func makeCatalog(_ asked: Asked) -> SystemVoiceCatalog {
        SystemVoiceCatalog(enumerate: { [milena] prefix in
            asked.prefixes.append(prefix)
            return prefix == "ru" ? [milena] : []
        })
    }

    func testVoicesAreAskedOncePerLanguage() {
        let asked = Asked()
        let catalog = makeCatalog(asked)
        XCTAssertEqual(catalog.voices(languagePrefix: "ru"), [milena])
        XCTAssertEqual(catalog.voices(languagePrefix: "RU"), [milena])
        XCTAssertEqual(catalog.voices(languagePrefix: "ru"), [milena])
        XCTAssertEqual(asked.prefixes, ["ru"])
        XCTAssertEqual(catalog.voices(languagePrefix: "de"), [])
        XCTAssertEqual(catalog.voices(languagePrefix: "de"), [])
        XCTAssertEqual(asked.prefixes, ["ru", "de"])
    }

    func testKnownVoicesNeverAskTheSystem() {
        let asked = Asked()
        let catalog = makeCatalog(asked)
        XCTAssertNil(catalog.knownVoices(languagePrefix: "ru"))
        XCTAssertEqual(asked.prefixes, [])
        catalog.voices(languagePrefix: "ru")
        XCTAssertEqual(catalog.knownVoices(languagePrefix: "ru"), [milena])
        XCTAssertNil(catalog.knownVoices(languagePrefix: "de"))
        XCTAssertEqual(asked.prefixes, ["ru"])
    }

    func testChangedVoiceSetIsAskedAgain() {
        let asked = Asked()
        let catalog = makeCatalog(asked)
        catalog.voices(languagePrefix: "ru")
        catalog.forget()
        XCTAssertNil(catalog.knownVoices(languagePrefix: "ru"))
        XCTAssertEqual(catalog.voices(languagePrefix: "ru"), [milena])
        XCTAssertEqual(asked.prefixes, ["ru", "ru"])
    }
}
