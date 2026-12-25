import Foundation

/// Recordings the iPhone did not finish (the app stopped mid-note): their
/// sidecar still says `isComplete == false`. Every audio original is
/// checked, not the note list (which groups files into notes).
///
/// `createdSince` limits the check to originals created at or after that
/// moment (a file whose date cannot be read is checked anyway): the iPhone
/// passes the start of its last completed scan, less `scanMargin`, so a
/// launch reads a few sidecars instead of every audio sidecar of the library.
public enum RecordingRecovery {
    /// Taken off the stored start of the last scan before the next one.
    public static let scanMargin: TimeInterval = 3600

    public static func incompleteRecordings(createdSince: Date? = nil,
                                            fileManager: FileManager = .default) -> [URL] {
        let directory = FileStore.recordingsDirectory()
        let audio = ((try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: createdSince == nil ? nil : [.creationDateKey],
            options: [.skipsHiddenFiles])) ?? [])
            .filter { FileStore.isAudioFile($0) && !FileStore.isDerivedAudioFile($0) }
            .filter { url in
                guard let createdSince, let created = creationDate(of: url) else { return true }
                return created >= createdSince
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return audio.filter { url in
            // Only a recording this device's recorder started carries
            // `isComplete`; notes from the Mac or imports never do, so they are
            // not candidates and not an error (2026-11-21: ~5 600 log lines a day).
            guard let data = try? Data(contentsOf: RecordingMetadata.metadataURL(for: url)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["isComplete"] as? Bool == false else { return false }
            do {
                return !(try RecordingMetadata.load(for: url).isComplete)
            } catch {
                log("RecordingRecovery: failed to load metadata for \(url.lastPathComponent): \(error)")
                return false
            }
        }
    }

    /// The file's creation date: when a recording started.
    public static func creationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    /// Where the next scan's window starts (before `scanMargin`): when this
    /// scan began, or earlier for a recording it left open (the one being
    /// recorded now, one it could not close), so a later crash of that one is
    /// still found. Nil when such a file has no readable date: the next scan
    /// checks everything.
    public static func nextScanStart(scanStartedAt: Date, keptOpen: [URL]) -> Date? {
        var start = scanStartedAt
        for url in keptOpen {
            guard let created = creationDate(of: url) else { return nil }
            start = min(start, created)
        }
        return start
    }

    public static func markAsComplete(_ url: URL) throws {
        let metadata = try RecordingMetadata.load(for: url)
        // A plain string would not outlive the write; any other text stays without being named.
        try NoteChange.make("recorder", [
            "live_text": metadata.plainText, "seconds": metadata.duration, "is_complete": true,
            "started_at": Int(metadata.timestamp.timeIntervalSince1970 * 1000),
        ], of: url)
    }
}
