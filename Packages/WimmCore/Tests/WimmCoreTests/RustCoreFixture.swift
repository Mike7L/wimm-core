import XCTest
@testable import WimmInfrastructure

/// The real core's functions. `WIMM_TEST_SEARCH_DYLIB` names a built
/// `libwimm_core.dylib` (`scripts/build_core_library.sh`); without it the test is skipped.
/// `test_wimm_fast.sh` and the release gate build it.
func builtCoreFunctions() throws -> RustCore.Functions {
    guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
        throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library")
    }
    return try .init(library: URL(fileURLWithPath: path))
}

/// The real core on a library that is not there, for operations that read no notes.
func builtCore() throws -> RustCore {
    try XCTUnwrap(RustCore(builtCoreFunctions(), base: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
}
