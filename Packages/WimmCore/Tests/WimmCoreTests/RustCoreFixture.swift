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
