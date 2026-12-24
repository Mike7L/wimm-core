import XCTest
import WimmInfrastructure

/// The real Rust core on `base`. `WIMM_TEST_SEARCH_DYLIB` names a built `libwimm_core.dylib`
/// (`scripts/build_studio_search.sh`; the release gate sets it); without it the test is skipped.
func builtCore(at base: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)) throws -> RustCore {
    guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
        throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library")
    }
    return try XCTUnwrap(RustCore(.init(library: URL(fileURLWithPath: path)), base: base))
}
