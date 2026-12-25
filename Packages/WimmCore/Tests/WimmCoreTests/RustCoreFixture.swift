import WimmDomain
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

extension XCTestCase {
    /// An empty library for this test, with the real core on it: what `StoragePaths` names and `NoteChange` writes to.
    /// Returns its `Recordings`.
    func openTestLibrary() throws -> URL {
        let functions = try builtCoreFunctions()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wimm-library-" + UUID().uuidString, isDirectory: true)
        let old = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        setenv("WIMM_BASE_DIR", base.path, 1)
        addTeardownBlock {
            RustCore.current = nil
            if let old { setenv("WIMM_BASE_DIR", old, 1) } else { unsetenv("WIMM_BASE_DIR") }
            try? FileManager.default.removeItem(at: base)
        }
        try FileStore.ensureDirectoryExists()
        RustCore.current = try XCTUnwrap(RustCore(functions, base: StoragePaths.baseDirectory()))
        return FileStore.recordingsDirectory()
    }
}

/// Test data: sets these keys in the sidecar of `file`, beside what it says already. A nil value removes its key.
func putSidecar(_ values: [String: Any?], for file: URL) throws {
    let url = FileStore.metadataURL(forRecordingURL: file)
    var sidecar: [String: Any] = [:]
    if let data = try? Data(contentsOf: url) {
        sidecar = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    for (key, value) in values { sidecar[key] = value }
    try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
}

/// What the iPhone's recorder keeps of a recording (`RecordingMetadata`).
func recorderState(of file: URL, transcription: Any = "", isComplete: Bool) -> [String: Any] {
    ["recordingURL": FileStore.relativePath(for: file), "transcription": transcription, "duration": 4,
     "timestamp": "2026-12-01T10:00:00Z", "isComplete": isComplete, "lastSaved": "2026-12-01T10:00:04Z"]
}

/// The library of a test workspace as on the Mac: the notes and the marks in `root/library`, and
/// `root/recordings`, which the registry names, a link to the notes. `library/Recordings` is empty.
func makeLinkedLibrary(in root: URL) throws -> (marks: AgentMarkStore, core: RustCore) {
    let library = root.appendingPathComponent("library"), notes = library.appendingPathComponent("Recordings")
    try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("recordings"), withDestinationURL: notes)
    return (AgentMarkStore(directory: library.appendingPathComponent("AgentState")),
            try XCTUnwrap(RustCore(builtCoreFunctions(), base: library)))
}

/// Preparation offers the newest notes first and moves the pass boundary by these times.
func setChanged(_ note: URL, _ date: Date) throws {
    for url in [note, FileStore.metadataURL(forRecordingURL: note)] {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}
