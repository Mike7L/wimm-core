import Foundation

/// One open directory for a pass that asks about thousands of its files.
/// A file is looked up by name through the directory (`fstatat`): one system
/// call for what `FileManager.attributesOfItem`, `fileExists` and a path
/// resolution spent a dozen on (2026-12-07: the local-edit scan made 312 000
/// calls every two minutes for a ledger of 10 708 entries).
final class LedgerDirectoryScan {
    struct File: Sendable {
        let stamp: RecordingSyncMetadata.SidecarStamp
        /// The name is a link: what it points at is not what was measured.
        let isSymlink: Bool
        /// The Finder's hidden flag (`UF_HIDDEN`); a leading dot is the caller's to check.
        let isHidden: Bool

        var modified: Date {
            Date(timeIntervalSince1970: TimeInterval(stamp.seconds) + TimeInterval(stamp.nanoseconds) / 1_000_000_000)
        }
    }

    let path: String
    private let descriptor: Int32

    /// nil when the directory cannot be opened (gone, not a directory).
    init?(path: String) {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        self.path = path
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    /// The file itself, links not followed; nil when the directory has no such name.
    func file(named name: String) -> File? {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return File(
            stamp: RecordingSyncMetadata.SidecarStamp(info),
            isSymlink: (info.st_mode & S_IFMT) == S_IFLNK,
            isHidden: (info.st_flags & UInt32(UF_HIDDEN)) != 0
        )
    }

    /// Every name in the directory at `path` except dot-files, in the
    /// directory's own order: one sweep that keeps nothing.
    static func forEachName(in path: String, _ body: (String) -> Void) {
        guard let stream = opendir(path) else { return }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard !name.hasPrefix(".") else { continue }
            body(name)
        }
    }
}
