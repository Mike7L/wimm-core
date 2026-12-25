import Foundation
import ImageIO
import UniformTypeIdentifiers

public final class DefaultFileStore: @unchecked Sendable {
    public static let shared = DefaultFileStore()
    private init() {}

    private let dfFileName: DateFormatter = {
        let f = DateFormatter(); f.locale = .init(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd_HH-mm-ss"; return f
    }()
    private let dfMinuteFileName: DateFormatter = {
        let f = DateFormatter()
        f.locale = .init(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm"
        f.isLenient = false
        return f
    }()
    private let dfStreamFileName: DateFormatter = {
        let f = DateFormatter(); f.locale = .init(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd_HHmmss"; return f
    }()

    public func baseDirectory() -> URL { StoragePaths.baseDirectory() }

    public func relativePath(for url: URL) -> String { StoragePaths.relativePath(for: url) }

    public func resolveRelativePath(_ path: String) -> URL { StoragePaths.resolveRelativePath(path) }

    public func recordingsDirectory() -> URL { baseDirectory().appendingPathComponent("Recordings", isDirectory: true) }
    public func audioDirectory() -> URL { recordingsDirectory() }
    public func trashDirectory() -> URL { baseDirectory().appendingPathComponent("Trash", isDirectory: true) }
    public func temporaryDirectory() -> URL { URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true) }
    
    public func ensureDirectoryExists() throws {
        // Create recordings and trash directories
        try FileManager.default.createDirectory(at: recordingsDirectory(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashDirectory(), withIntermediateDirectories: true)
    }

    public let supportedDocumentExtensions: Set<String> =
        AttachmentTypeHelper.pdfExtensions
        .union(AttachmentTypeHelper.imageExtensions)
        .union(AttachmentTypeHelper.textExtensions)
        .union(AttachmentTypeHelper.officeExtensions)
    public let supportedAudioExtensions: Set<String> = ["m4a", "mp3", "wav", "aiff", "aif", "caf", "flac", "aac", "opus", "oga", "ogg"]

    public func isAudioFile(_ url: URL) -> Bool {
        supportedAudioExtensions.contains(url.pathExtension.lowercased())
    }
    
    /// `_mini`/`_micro` are generated copies of a recording, smaller for an upload, never a note's
    /// own file — use this instead of ad-hoc suffix checks.
    public func isDerivedAudioFile(_ url: URL) -> Bool {
        let base = url.deletingPathExtension().lastPathComponent
        return base.hasSuffix("_mini") || base.hasSuffix("_micro")
    }

    /// Strips trailing `_mini`/`_micro` derived-audio suffixes, if present, to recover the
    /// session base name those files were generated from. Loops so cascaded junk from the
    /// derive-from-derived bug ("..._micro_mini") still resolves to the true base.
    public func strippingDerivedAudioSuffix(_ base: String) -> String {
        var base = base
        while true {
            if base.hasSuffix("_mini") { base = String(base.dropLast(5)); continue }
            if base.hasSuffix("_micro") { base = String(base.dropLast(6)); continue }
            return base
        }
    }
    
    public func isSupportedRecordingFile(_ url: URL) -> Bool {
        isAudioFile(url) || supportedDocumentExtensions.contains(url.pathExtension.lowercased())
    }

    /// Returns an available URL for a newly allocated identity. In the
    /// extraordinarily unlikely event of a short-ID collision in the same
    /// minute, the visible ID expands deterministically.
    public func newRecordingURL(
        identity: RecordingIdentity,
        extension: String = "m4a",
        in directory: URL? = nil
    ) -> URL {
        let directory = directory ?? recordingsDirectory()
        for length in [8, 12, 32] {
            let candidate = directory.appendingPathComponent(
                identity.fileName(extension: `extension`, idLength: length)
            )
            let metadata = metadataURL(forRecordingURL: candidate)
            if !FileManager.default.fileExists(atPath: candidate.path),
               !FileManager.default.fileExists(atPath: metadata.path) {
                return candidate
            }
        }

        let base = identity.fileName(extension: "", idLength: 32)
        var index = 2
        while true {
            let candidate = directory
                .appendingPathComponent("\(base)_\(index)")
                .appendingPathExtension(`extension`)
            if !FileManager.default.fileExists(atPath: candidate.path),
               !FileManager.default.fileExists(atPath: metadataURL(forRecordingURL: candidate).path) {
                return candidate
            }
            index += 1
        }
    }

    /// Three name shapes are live on disk and all of them must keep parsing:
    /// second-precision (the format `RecordingIdentity` writes, and what the
    /// oldest captures used), the minute-truncated variant written between
    /// 2026-07-27 and 2026-07-31, and the `Wimm_Stream_` segments.
    public func recordingDateFromFileName(_ url: URL) -> Date? {
        let base = url.deletingPathExtension().lastPathComponent
        if base.hasPrefix("Wimm_Stream_") {
            let suffix = base.dropFirst("Wimm_Stream_".count)
            let stamp = String(suffix.prefix(15))
            return dfStreamFileName.date(from: stamp)
        }
        if base.hasPrefix("Wimm_") {
            let rawStamp = String(base.dropFirst("Wimm_".count))
            let stamp = String(rawStamp.prefix(19))
            if let date = dfFileName.date(from: stamp) {
                return date
            }
            return dfMinuteFileName.date(from: String(rawStamp.prefix(16)))
        }
        return nil
    }

    public func screenshotURL(forRecordingURL recording: URL) -> URL {
        let base = recording.deletingPathExtension().lastPathComponent
        return recording.deletingLastPathComponent().appendingPathComponent("\(base).heic")
    }
    
    public func metadataURL(forRecordingURL recording: URL) -> URL {
        let base = recording.deletingPathExtension().lastPathComponent
        let dir = recording.deletingLastPathComponent()
        let newURL = dir.appendingPathComponent("\(base).meta.json")
        let legacyURL = dir.appendingPathComponent("\(base).metadata.json")
        
        if FileManager.default.fileExists(atPath: newURL.path) {
            return newURL
        }
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            return legacyURL
        }
        return newURL
    }
    
    /// Best-effort attempt to apply file timestamps. Some platforms/filesystems may reject setting `.creationDate`.
    @discardableResult
    public func trySetFileDates(_ url: URL, created: Date?, modified: Date?) -> Bool {
        var attrs: [FileAttributeKey: Any] = [:]
        if let created { attrs[.creationDate] = created }
        if let modified { attrs[.modificationDate] = modified }
        guard !attrs.isEmpty else { return true }

        do {
            try FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
            return true
        } catch {
            // Retry without creationDate (e.g. iOS or some FS might reject it).
            if created != nil, modified != nil {
                do {
                    try FileManager.default.setAttributes([.modificationDate: modified as Any], ofItemAtPath: url.path)
                    return true
                } catch {
                    return false
                }
            }
            return false
        }
    }
}

// MARK: - Legacy Compatibility

public enum FileStore {
    public static func baseDirectory() -> URL { DefaultFileStore.shared.baseDirectory() }
    public static func recordingsDirectory() -> URL { DefaultFileStore.shared.recordingsDirectory() }
    public static func audioDirectory() -> URL { DefaultFileStore.shared.audioDirectory() }
    public static func trashDirectory() -> URL { DefaultFileStore.shared.trashDirectory() }
    public static func temporaryDirectory() -> URL { DefaultFileStore.shared.temporaryDirectory() }
    public static func ensureDirectoryExists() throws { try DefaultFileStore.shared.ensureDirectoryExists() }
    
    // Properties are a bit annoying to proxy directly if they are computed
    public static var supportedDocumentExtensions: Set<String> { DefaultFileStore.shared.supportedDocumentExtensions }
    public static var supportedAudioExtensions: Set<String> { DefaultFileStore.shared.supportedAudioExtensions }

    public static func isAudioFile(_ url: URL) -> Bool { DefaultFileStore.shared.isAudioFile(url) }
    public static func isSupportedRecordingFile(_ url: URL) -> Bool { DefaultFileStore.shared.isSupportedRecordingFile(url) }
    public static func isDerivedAudioFile(_ url: URL) -> Bool { DefaultFileStore.shared.isDerivedAudioFile(url) }
    public static func strippingDerivedAudioSuffix(_ base: String) -> String { DefaultFileStore.shared.strippingDerivedAudioSuffix(base) }

    public static func relativePath(for url: URL) -> String { DefaultFileStore.shared.relativePath(for: url) }
    /// A path stored in a sidecar: a `file://` URL, an absolute path, or a
    /// path relative to the library.
    public static func resolveStoredPath(_ raw: String) -> URL? {
        if let url = URL(string: raw), url.isFileURL { return url.standardizedFileURL }
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw).standardizedFileURL }
        guard !raw.isEmpty, !raw.contains("://") else { return nil }
        return resolveRelativePath(raw).standardizedFileURL
    }

    public static func resolveRelativePath(_ path: String) -> URL { DefaultFileStore.shared.resolveRelativePath(path) }

    public static func newRecordingURL(
        identity: RecordingIdentity,
        extension: String = "m4a",
        in directory: URL? = nil
    ) -> URL {
        DefaultFileStore.shared.newRecordingURL(
            identity: identity,
            extension: `extension`,
            in: directory
        )
    }
    public static func recordingDateFromFileName(_ url: URL) -> Date? { DefaultFileStore.shared.recordingDateFromFileName(url) }

    public static func screenshotURL(forRecordingURL recording: URL) -> URL { DefaultFileStore.shared.screenshotURL(forRecordingURL: recording) }
    public static func metadataURL(forRecordingURL recording: URL) -> URL { DefaultFileStore.shared.metadataURL(forRecordingURL: recording) }
    @discardableResult
    public static func trySetFileDates(_ url: URL, created: Date?, modified: Date?) -> Bool {
        DefaultFileStore.shared.trySetFileDates(url, created: created, modified: modified)
    }
}

// MARK: - Metadata sidecar helpers

extension FileStore {
    /// Posted by `NoteChange` after a write; the object is the sidecar's URL.
    public static let sidecarDidChange = Notification.Name("Wimm.sidecarDidChange")

    /// Stores the text heard while recording: as `localTranscript`, and as the transcript until a
    /// file run makes one. Empty text writes nothing.
    public static func storeLiveText(_ text: String, for recordingURL: URL) {
        _ = try? NoteChange.make("live", ["text": text], of: recordingURL)
    }

    /// The sidecar's `transcription` value as a dictionary. iPhone builds
    /// before `storeLiveText` wrote it as a plain string — the live on-device
    /// text. Read as a dictionary, that string is both the transcript and the
    /// realtime text (`localTranscript`), so the first file run that replaces
    /// the transcript no longer throws the live text away.
    public static func transcriptionDictionary(from value: Any?) -> [String: Any]? {
        if let dict = value as? [String: Any] { return dict }
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return ["transcript": text, "localTranscript": text,
                "speechStatus": TranscriptionSpeechStatus.speech.rawValue]
    }
}
