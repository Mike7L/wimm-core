import WimmDomain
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

extension XCTestCase {
    /// The real core as this program's own, for a test that has no notes.
    func useBuiltCore() throws {
        RustCore.current = try builtCore()
        addTeardownBlock { RustCore.current = nil }
    }

    /// An empty library for this test, with the real core on it: what `StoragePaths` names and `NoteChange` writes to.
    /// Returns its `Recordings`.
    func openTestLibrary() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wimm-library-" + UUID().uuidString, isDirectory: true)
        let core = try builtCore(at: base)
        let old = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        setenv("WIMM_BASE_DIR", base.path, 1)
        addTeardownBlock {
            RustCore.current = nil
            if let old { setenv("WIMM_BASE_DIR", old, 1) } else { unsetenv("WIMM_BASE_DIR") }
            try? FileManager.default.removeItem(at: base)
        }
        try FileStore.ensureDirectoryExists()
        RustCore.current = core
        return FileStore.recordingsDirectory()
    }
}

/// Test data: sets these keys in the sidecar of `file`, beside what it says already.
func putSidecar(_ values: [String: Any], for file: URL) throws {
    let url = FileStore.metadataURL(forRecordingURL: file)
    var sidecar: [String: Any] = [:]
    if let data = try? Data(contentsOf: url) {
        sidecar = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    sidecar.merge(values) { $1 }
    try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
}
