import XCTest
import WimmInfrastructure

final class ModelSelectionSharedDefaultsTests: XCTestCase {
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "wimm.modelselection.tests.\(UUID().uuidString)"
        setenv("WIMM_DEFAULTS_SUITE", suiteName, 1)
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        forgetStandardModels()
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        forgetStandardModels()
        unsetenv("WIMM_DEFAULTS_SUITE")
        super.tearDown()
    }

    /// The test host's own defaults outlive a run, and `transcribeModel` falls back to them.
    private func forgetStandardModels() {
        for key in [DefaultsKey.capabilityHearModel, DefaultsKey.transcribeModel] { UserDefaults.standard.removeObject(forKey: key) }
    }

    func testHearModelReadsFromSharedSuiteBeforeEnvironment() {
        let suite = UserDefaults(suiteName: suiteName)
        suite?.set("gemini-2.5-flash", forKey: DefaultsKey.capabilityHearModel)
        setenv("GEMINI_TRANSCRIBE_MODEL", "gemini-from-environment", 1)
        defer { unsetenv("GEMINI_TRANSCRIBE_MODEL") }

        let model = ModelSelection.transcribeModel
        XCTAssertEqual(model, "gemini-2.5-flash")
    }

    func testSetModelWritesToSharedSuite() {
        XCTAssertTrue(ModelSelection.setTranscribeModel(" gemini-test-hear "))
        let suite = UserDefaults(suiteName: suiteName)
        XCTAssertEqual(
            suite?.string(forKey: DefaultsKey.capabilityHearModel),
            "gemini-test-hear"
        )
    }

    func testResolveCopiesStandardHearModelIntoSharedSuite() {
        UserDefaults.standard.set("gemini-2.5-pro", forKey: DefaultsKey.capabilityHearModel)
        defer { UserDefaults.standard.removeObject(forKey: DefaultsKey.capabilityHearModel) }

        let model = ModelSelection.transcribeModel
        XCTAssertEqual(model, "gemini-2.5-pro")

        let suite = UserDefaults(suiteName: suiteName)
        XCTAssertEqual(
            suite?.string(forKey: DefaultsKey.capabilityHearModel),
            "gemini-2.5-pro"
        )
    }

    /// An OpenRouter id stored by an older version has no route: such a setting transcribes with the default.
    func testHearModelIgnoresAnotherProvider() {
        XCTAssertFalse(ModelSelection.setTranscribeModel("openai/gpt-test"))
        XCTAssertFalse(ModelSelection.setTranscribeModel("  "))
        let suite = UserDefaults(suiteName: suiteName)
        XCTAssertNil(suite?.string(forKey: DefaultsKey.capabilityHearModel))
        let names = ["GEMINI_TRANSCRIBE_MODEL", "GEMINI_MODEL"]
        let saved = names.map { ProcessInfo.processInfo.environment[$0] }
        names.forEach { unsetenv($0) }
        defer { for (name, value) in zip(names, saved) { if let value { setenv(name, value, 1) } } }

        suite?.set("openai/gpt-test", forKey: DefaultsKey.capabilityHearModel)
        XCTAssertEqual(ModelSelection.transcribeModel, ModelSelection.defaultGeminiModel)
        for id in ["whisper/large-v3", "whisper:large-v3", ParakeetModel.ultra, "models/gemini-test"] {
            XCTAssertFalse(ModelSelection.namesAnotherProvider(id), id)
        }
    }

    func testConversationModelDefaultsToTheFastGeminiModel() {
        UserDefaults.standard.removeObject(forKey: DefaultsKey.conversationModel)
        XCTAssertEqual(ModelSelection.conversationModel, ModelSelection.defaultConversationModel)
    }

    func testConversationModelIsStoredAndReadBack() {
        defer { UserDefaults.standard.removeObject(forKey: DefaultsKey.conversationModel) }
        XCTAssertTrue(ModelSelection.setConversationModel(" models/gemini-test-pro "))
        XCTAssertEqual(ModelSelection.conversationModel, "gemini-test-pro")
        XCTAssertEqual(UserDefaults(suiteName: suiteName)?.string(forKey: DefaultsKey.conversationModel), "gemini-test-pro")
    }

    /// The conversation stream speaks Gemini only: another provider's id is
    /// refused when set and ignored when found, never swapped without a word.
    func testConversationModelRefusesAnotherProvider() {
        defer { UserDefaults.standard.removeObject(forKey: DefaultsKey.conversationModel) }
        XCTAssertFalse(ModelSelection.setConversationModel("openai/gpt-test"))
        XCTAssertFalse(ModelSelection.setConversationModel("  "))
        XCTAssertNil(UserDefaults(suiteName: suiteName)?.string(forKey: DefaultsKey.conversationModel))

        UserDefaults(suiteName: suiteName)?.set("openai/gpt-test", forKey: DefaultsKey.conversationModel)
        XCTAssertEqual(ModelSelection.conversationModel, ModelSelection.defaultConversationModel)
    }

    /// Without an explicit suite a test process must never reach the real
    /// app settings — that is how test runs kept resetting the macOS app's
    /// transcription model to `gemini-2.5-flash`.
    func testTestProcessNeverWritesTheRealAppSuite() {
        unsetenv("WIMM_DEFAULTS_SUITE")
        XCTAssertNotEqual(SharedUserDefaults.suiteName, SharedUserDefaults.defaultSuiteName)

        let real = UserDefaults(suiteName: SharedUserDefaults.defaultSuiteName)
        let before = real?.string(forKey: DefaultsKey.capabilityHearModel)
        ModelSelection.setTranscribeModel("test-never-in-real-suite")
        defer { UserDefaults.standard.removeObject(forKey: DefaultsKey.capabilityHearModel) }

        XCTAssertEqual(real?.string(forKey: DefaultsKey.capabilityHearModel), before)
        XCTAssertEqual(ModelSelection.transcribeModel, "test-never-in-real-suite")
    }
}
