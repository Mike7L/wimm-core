import XCTest
@testable import WimmInfrastructure

/// The real core's functions. `WIMM_TEST_SEARCH_DYLIB` names a built
/// `libwimm_core.dylib` (`scripts/build_studio_search.sh`); without it the test is skipped.
func builtCoreFunctions() throws -> RustCore.Functions {
    guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
        throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library")
    }
    return try .init(library: URL(fileURLWithPath: path))
}
