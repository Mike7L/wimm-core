import Foundation

/// Pure path resolution for the on-disk note store. Single source of truth
/// for the base directory and the relative-path scheme used by persisted
/// JSON (notes, attachments, segments). `FileStore` (same module)
/// delegates here so both layers resolve identically.
public enum StoragePaths {
    public static func baseDirectory() -> URL {
        // Allow tests or power users to override the base directory via env var.
        if let override = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"],
            !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return listingForm(of: URL(fileURLWithPath: override, isDirectory: true))
        }

        // A test process never defaults to the real library. Tests that did
        // not set WIMM_BASE_DIR used to list all ~6.8k real notes, and on
        // 2026-10-23 one ran the WIMM_TEST_MODE mock analysis over a real
        // note and stamped "Mocked Note Title" into its sidecar.
        if isTestProcess {
            return isolatedTestBaseDirectory
        }

        #if os(iOS)
            return deviceBaseDirectory
        #else
            // macOS: Store under ~/Library/Application Support/Wimm (platform-conventional)
            let fm = FileManager.default
            if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                return support.appendingPathComponent("Wimm", isDirectory: true).absoluteURL
            }
            // Fallback
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
                .appendingPathComponent("Wimm", isDirectory: true).absoluteURL
        #endif
    }

    #if os(iOS)
        /// The iPhone library, found once per process: the App Group
        /// container (shared with the extensions), else Documents.
        private static let deviceBaseDirectory: URL = {
            let fm = FileManager.default
            let parent = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.com.wimm.app")
                ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            return listingForm(of: parent.appendingPathComponent("Wimm", isDirectory: true).absoluteURL)
        }()
    #endif

    /// `url` spelled the way a directory listing spells it: its real path.
    ///
    /// `FileManager.contentsOfDirectory(at:)` returns real paths
    /// (`/private/var/…`), while `/var/…` names the same file through a
    /// symlink, and `resolvingSymlinksInPath()` goes the wrong way: it drops
    /// `/private`. A library spelled `/var/…` therefore gave one note two
    /// URLs, the built one (`recordingsDirectory()` + name) and the listed
    /// one, which are unequal as URLs and have different relative paths. The
    /// library is always named by its real path, so the two agree; code that
    /// has to resolve a symlink uses this, never `resolvingSymlinksInPath()`.
    /// Parts that do not exist yet are kept as given.
    public static func listingForm(of url: URL) -> URL {
        var missing: [String] = []
        var path = url.path
        while true {
            if let real = realpath(path, nil) {
                defer { free(real) }
                let whole = missing.reversed().reduce(String(cString: real)) {
                    ($0 as NSString).appendingPathComponent($1)
                }
                return URL(fileURLWithPath: whole, isDirectory: url.hasDirectoryPath)
            }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path || parent.isEmpty { return url }
            missing.append((path as NSString).lastPathComponent)
            path = parent
        }
    }

    /// XCTest is loaded, or the process runs with the `WIMM_TEST_MODE`
    /// mocks (e.g. a CLI child spawned by a test).
    public static var isTestProcess: Bool {
        isRunningUnderXCTest || ProcessInfo.processInfo.environment["WIMM_TEST_MODE"] != nil
    }

    static let isRunningUnderXCTest: Bool = NSClassFromString("XCTestCase") != nil

    /// One empty directory per test process.
    public static let isolatedTestBaseDirectory: URL = listingForm(of: FileManager.default.temporaryDirectory
        .appendingPathComponent("wimm-test-library-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true))

    public static func relativePath(for url: URL) -> String {
        let base = baseDirectory().path
        let target = url.path
        if target.hasPrefix(base) {
            var rel = String(target.dropFirst(base.count))
            if rel.hasPrefix("/") { rel = String(rel.dropFirst()) }
            return rel
        }
        return target
    }

    public static func resolveRelativePath(_ path: String) -> URL {
        if path.contains("://"), let url = URL(string: path) {
            return url
        }
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        let base = baseDirectory()
        let original = base.appendingPathComponent(path)
        if let fileName = RecordingIdentity.recordingFileName(in: path) {
            let portable = RecordingIdentity.portableLegacyFileName(fileName)
            if portable != fileName, !FileManager.default.fileExists(atPath: original.path) {
                let migrated = base.appendingPathComponent("Recordings").appendingPathComponent(portable)
                if FileManager.default.fileExists(atPath: migrated.path) { return migrated }
            }
        }
        return original
    }
}
