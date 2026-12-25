import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// The Rust files that `scripts/make_cli.sh` installs with this program: `wimm`, which serves MCP
/// (`MCPRustServer`), and the library `libwimm_core.dylib`.
enum RustPart {
    struct Missing: LocalizedError {
        let errorDescription: String?
    }

    /// The file that the environment variable `setting` gives by its absolute path, else the one
    /// beside this program, else the installed one: a development build and `WimmCLI.app` have none
    /// beside them.
    static func path(of file: String, setting: String) throws -> String {
        if let name = ProcessInfo.processInfo.environment[setting]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            guard name.hasPrefix("/") else { throw Missing(errorDescription: "\(setting) is not an absolute path: \(name)") }
            return name
        }
        // `wimm-cli` on PATH is a link to the installed program.
        let folders = [Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent(),
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/wimm")]
        for folder in folders.compactMap({ $0 }) {
            // By its listed name: in `Wimm.app` the path `wimm` is also `Wimm`, the old Mac app.
            guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.contains(file) == true else { continue }
            let path = folder.appendingPathComponent(file).path
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        throw Missing(errorDescription: "`\(file)` is not installed; run scripts/make_cli.sh")
    }
}

/// The Rust core in this process. There is no Swift version to fall back to.
enum RustCoreLibrary {
    static let environmentKey = "WIMM_CORE_LIBRARY"

    static func open() throws -> RustCore {
        let path = try RustPart.path(of: "libwimm_core.dylib", setting: environmentKey)
        let functions: RustCore.Functions
        do { functions = try .init(library: URL(fileURLWithPath: path)) } catch {
            throw RustPart.Missing(errorDescription: "\(path) does not load (\(error.localizedDescription)); run scripts/make_cli.sh")
        }
        guard let core = RustCore(functions, base: StoragePaths.baseDirectory()) else {
            throw RustPart.Missing(errorDescription: "\(path) does not open the library folder")
        }
        try SecretaryCore.check(core)
        RustCore.current = core
        return core
    }

    /// For a command that changes notes, before it works on them: only the core writes, and only
    /// about files of the library's `Recordings`.
    static func openToWrite(_ files: [URL] = []) throws {
        _ = try open()
        func path(_ folder: URL) -> String { folder.resolvingSymlinksInPath().path }
        let library = FileStore.recordingsDirectory()
        for file in files where path(file.deletingLastPathComponent()) != path(library) {
            throw RustPart.Missing(errorDescription: "\(file.path) is not a note of \(library.path); nothing was written")
        }
    }
}
