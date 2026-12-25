import XCTest

@testable import WimmInfrastructure

final class PromptLoaderTests: XCTestCase {
    func testLoadsPromptFromModuleBundle() {
        let prompt = PromptLoader.load("ocr_image_extraction")
        XCTAssertFalse(prompt.hasPrefix("Error:"), "prompt should resolve from the bundle")
        XCTAssertFalse(prompt.isEmpty)
    }

    func testMissingPromptReturnsError() {
        XCTAssertTrue(PromptLoader.load("non_existent_prompt").hasPrefix("Error: Failed to load prompt 'non_existent_prompt'"))
    }
}
