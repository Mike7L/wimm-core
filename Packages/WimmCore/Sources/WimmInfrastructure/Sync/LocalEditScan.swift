import Foundation
import WimmDomain

// The local-edit scan: which notes changed on this device since they last
// matched the cloud. It runs over the whole ledger every two minutes and is
// the only thing that notices an edit made by another process (the CLI, the
// MCP server, the web panel), so it has to stay complete and be cheap: one
// open directory and one or two `fstatat` calls per entry, where it used to
// spend ~29 system calls per entry and list the whole folder as URLs.

extension CloudRecordingSyncService {
    /// What the scan decides for one ledger entry.
    enum LocalEditCheck: Equatable {
        case skip
        case upload(URL)
        /// A legacy entry without a local version: record this one as its baseline.
        case baseline(Date)
        /// The entry's file is gone or has a preview's name: the note the
        /// library lists for it decides (`settled`).
        case unsettled(URL, version: Date?)
    }

    /// The scan of one pass; nothing in here awaits. Entries are taken in the
    /// order given and the scan stops queueing at `limit` uploads. `noteFiles`
    /// is the service's index, kept between passes.
    static func localEdits(
        among entries: [RecordingSyncEntry],
        limit: Int,
        noteFiles: inout NoteFileIndex
    ) -> (uploads: [(syncId: SyncRecordingID, localURL: URL, updatedAt: Date)], baselines: [SyncRecordingID: Date]) {
        RecordingSyncMetadata.loadPersistedCache()
        // Per pass, not per entry: each lookup reads the environment and
        // resolves the trash folder's real path, ~10k times a pass.
        let base = FileStore.baseDirectory()
        let trashPrefix = trashPathPrefix()
        var files = LedgerFiles(base: base, trashPrefix: trashPrefix)
        // What each entry's own files say. The pool drains each entry's
        // Foundation temporaries (paths, attribute dictionaries) before the next.
        let checks: [LocalEditCheck] = entries.map { entry in
            autoreleasepool {
                files.check(entry) ?? localEditCheck(entry, base: base, trashPrefix: trashPrefix)
            }
        }
        // The few left open share one sweep of their directory's names, and
        // none at all while that directory is as the last sweep found it.
        noteFiles.beginPass(expecting: checks.compactMap { (check: LocalEditCheck) -> URL? in
            if case .unsettled(let url, _) = check { return url }
            return nil
        })
        var baselines: [SyncRecordingID: Date] = [:]
        var uploads: [(syncId: SyncRecordingID, localURL: URL, updatedAt: Date)] = []
        for (entry, check) in zip(entries, checks) where uploads.count < limit {
            let decided = autoreleasepool { settled(check, entry: entry, noteFiles: &noteFiles) }
            switch decided {
            case .skip, .unsettled:
                continue
            case .upload(let url):
                uploads.append((entry.syncId, url, Date()))
            case .baseline(let version):
                baselines[entry.syncId] = version
            }
        }
        return (uploads, baselines)
    }

    /// An `unsettled` check, decided by the note the library lists for the file.
    static func settled(_ check: LocalEditCheck, entry: RecordingSyncEntry, noteFiles: inout NoteFileIndex) -> LocalEditCheck {
        guard case .unsettled(let url, let version) = check else { return check }
        // Sent up as another file of the note (its screenshot): send the file
        // the library shows as the note this time.
        if case .moved(let note) = resolveLedgerFile(entry, at: url, note: { noteFiles.note(for: url) }) {
            return .upload(note)
        }
        return editCheck(entry, version: version) { url }
    }

    /// Whether the note's local version (newest of its file and its sidecar)
    /// moved past what the ledger holds. `url` is built only for an upload.
    static func editCheck(_ entry: RecordingSyncEntry, version: Date?, url: () -> URL) -> LocalEditCheck {
        guard let version else { return .skip }
        if let known = entry.localModifiedAt {
            return isNewer(version, than: known) ? .upload(url()) : .skip
        }
        // Ledger entries from before versions were tracked. An upload's
        // `updatedAt` is when it went up, so anything written later is a
        // real edit. A download's is the remote stamp, which says nothing
        // about local writes — take the current state as the baseline.
        let changed = entry.status == .uploaded
            && version.timeIntervalSince(entry.updatedAt) > legacyEditSlack
        return changed ? .upload(url()) : .baseline(version)
    }

    /// One entry asked the long way, through `FileManager`: a path that is not
    /// a plain file in an openable directory, or a file that is a link.
    static func localEditCheck(_ entry: RecordingSyncEntry, base: URL, trashPrefix: String) -> LocalEditCheck {
        let url = resolveLedgerPath(entry.localRelativePath, base: base)
        if isInTrash(url, trashPrefix: trashPrefix) { return .skip }
        if isOwnedByAnotherRecord(url, syncId: entry.syncId) { return .skip }
        let version = localVersion(of: url)
        if !FileManager.default.fileExists(atPath: url.path)
            || FileStore.isDerivedPreviewImage(url, sessionBase: FileRepository.canonicalSessionID(for: url)) {
            return .unsettled(url, version: version)
        }
        return editCheck(entry, version: version) { url }
    }

    /// The ledger's files as one pass sees them: each directory opened once
    /// and each file asked by name through it.
    struct LedgerFiles {
        private struct Directory {
            let files: LedgerDirectoryScan
            let isInTrash: Bool
        }

        private let base: String
        private let trashPrefix: String
        /// By path; nil for a directory that cannot be opened.
        private var directories: [String: Directory?] = [:]

        init(base: URL, trashPrefix: String) {
            self.base = base.path
            self.trashPrefix = trashPrefix
        }

        /// nil when this entry has to be asked the long way (`localEditCheck`).
        mutating func check(_ entry: RecordingSyncEntry) -> LocalEditCheck? {
            guard let place = Self.place(of: entry.localRelativePath, base: base),
                  let directory = directory(at: place.directory) else { return nil }
            // A file inside Trash is never sent up as a live note.
            if directory.isInTrash { return .skip }
            let primary = directory.files.file(named: place.name)
            if primary?.isSymlink == true { return nil }

            // `FileStore.metadataURL`: the sidecar under its current name,
            // else under the old one.
            let stem = (place.name as NSString).deletingPathExtension
            var sidecarName = stem + ".meta.json"
            var sidecar = directory.files.file(named: sidecarName)
            if sidecar == nil, let legacy = directory.files.file(named: stem + ".metadata.json") {
                sidecarName = stem + ".metadata.json"
                sidecar = legacy
            }
            if sidecar?.isSymlink == true { return nil }
            // Never send another record's file under this id.
            if let sidecar,
               let owner = RecordingSyncMetadata.readSyncID(
                   sidecarPath: place.directory + "/" + sidecarName, stamp: sidecar.stamp),
               owner != entry.syncId {
                return .skip
            }

            let version = [primary?.modified, sidecar?.modified].compactMap { $0 }.max()
            let path = place.directory + "/" + place.name
            if primary == nil || Self.hasPreviewExtension(place.name) {
                let url = URL(fileURLWithPath: path, isDirectory: false)
                if primary == nil
                    || FileStore.isDerivedPreviewImage(url, sessionBase: FileRepository.canonicalSessionID(for: url)) {
                    return .unsettled(url, version: version)
                }
            }
            return CloudRecordingSyncService.editCheck(entry, version: version) {
                URL(fileURLWithPath: path, isDirectory: false)
            }
        }

        private mutating func directory(at path: String) -> Directory? {
            if let known = directories[path] { return known }
            var opened: Directory?
            if let files = LedgerDirectoryScan(path: path) {
                // A file's real path is its directory's real path plus its
                // name, so the directory answers for every file in it.
                let real = StoragePaths.listingForm(
                    of: URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL).path
                opened = Directory(
                    files: files,
                    isInTrash: (real.hasSuffix("/") ? real : real + "/").hasPrefix(trashPrefix)
                )
            }
            directories.updateValue(opened, forKey: path)
            return opened
        }

        /// The ledger path as a directory and a plain file name in it; nil for
        /// anything else (a URL, `..`, a doubled or trailing slash).
        static func place(of path: String, base: String) -> (directory: String, name: String)? {
            guard !path.contains("://") else { return nil }
            let name: String, parent: String
            if let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) {
                name = String(path[path.utf8.index(after: slash)...])
                parent = String(path[..<slash])
            } else {
                name = path
                parent = ""
            }
            guard CloudRecordingSyncService.isPlainFileName(name) else { return nil }
            let isAbsolute = path.hasPrefix("/")
            var components = parent.isEmpty ? [] : parent.split(separator: "/", omittingEmptySubsequences: false)
            if isAbsolute, !components.isEmpty { components.removeFirst() }
            guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
            if isAbsolute {
                return components.isEmpty ? nil : (parent, name)
            }
            return (components.isEmpty ? base : base + "/" + parent, name)
        }

        /// Only an image can be a preview (`FileStore.previewImageSessionBase`).
        private static func hasPreviewExtension(_ name: String) -> Bool {
            DefaultFileStore.shared.previewImageExtensions.contains((name as NSString).pathExtension.lowercased())
        }
    }
}
