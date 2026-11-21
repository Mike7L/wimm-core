import Foundation

/// Recordings the iPhone did not finish (the app stopped mid-note): their
/// `.metadata.json` still says `isComplete == false`. Every audio original is
/// checked, not the note list (which groups files into notes).
public enum RecordingRecovery {
    public static func incompleteRecordings(fileManager: FileManager = .default) -> [URL] {
        let directory = FileStore.recordingsDirectory()
        let audio = ((try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { FileStore.isAudioFile($0) && !FileStore.isDerivedAudioFile($0) }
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

    public static func markAsComplete(_ url: URL) throws {
        var metadata = try RecordingMetadata.load(for: url)
        metadata.isComplete = true
        metadata.lastSaved = Date()
        try metadata.save()
    }
}
