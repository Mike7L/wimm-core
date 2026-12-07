import Foundation

/// Batch-owned view of a recordings directory. Its entries are checked for
/// change (mtime/identity) around every use, so a bundle is never collected
/// from a directory that changed meanwhile. The names are listed only for a
/// caller that asks for them (the backfill's candidates): collecting one bundle
/// needs none, and listing the whole folder for each one cost ~29 000 names
/// per saved note. File contents and sidecars are never cached.
public final class RecordingBundleDirectorySnapshot: @unchecked Sendable {
    private struct Version: Equatable {
        let modified: Date
        let inode: UInt64
    }
    private struct Listing {
        let version: Version
        let names: [String]
    }

    private let lock = NSLock()
    private var listings: [String: Listing] = [:]
    private var enumerationCount = 0

    public init() {}

    // Internal diagnostics let tests count actual listings, without filesystem tracing.
    var directoryEnumerationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return enumerationCount
    }

    /// The directory's files, listed once per directory version.
    func fileURLs(in directory: URL) throws -> [URL] {
        try stable(in: directory, listing: true) { names in
            // The hint spares a `stat` per name that only asks "is it a folder".
            names.map { directory.appendingPathComponent($0, isDirectory: false) }
        }
    }

    /// Runs `body` and returns its result only if no entry of `directory` was
    /// added, removed or renamed while it ran.
    func withUnchangedDirectory<T>(_ directory: URL, _ body: () throws -> T) throws -> T {
        try stable(in: directory, listing: false) { _ in try body() }
    }

    private func stable<T>(in directory: URL, listing: Bool, _ body: ([String]) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        let key = directory.standardizedFileURL.path
        // A changing directory must not produce an incomplete successful upload.
        // Bound retries under constant churn; the normal sync retry will try again.
        for _ in 0..<3 {
            let before = try version(of: directory)
            var names: [String] = []
            if listing {
                if let cached = listings[key], cached.version == before {
                    names = cached.names
                } else {
                    enumerationCount += 1
                    names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    guard try version(of: directory) == before else { continue }
                    listings[key] = Listing(version: before, names: names)
                }
            }
            do {
                let result = try body(names)
                guard try version(of: directory) == before else { continue }
                return result
            } catch {
                // A removal may have raced a stat in the body. Retry the new listing.
                if try version(of: directory) != before { continue }
                throw error
            }
        }
        listings.removeValue(forKey: key)
        throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "Recording directory changed during bundle collection; retry required"])
    }

    private func version(of directory: URL) throws -> Version {
        let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard let modified = attrs[.modificationDate] as? Date,
              let inode = attrs[.systemFileNumber] as? NSNumber else {
            throw CocoaError(.fileReadUnknown)
        }
        return Version(modified: modified, inode: inode.uint64Value)
    }
}
