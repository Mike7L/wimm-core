import Foundation
import os
import WimmDomain

/// Turns one file the iPhone share extension dropped into `ShareInbox/` into
/// a note, through the Rust core (`Rust/crates/wimm-core/src/share_import.rs`).
/// The share extension runs it right away (and then sends the note to iCloud
/// itself, `ShareUploadHandoff`); the app runs it for anything the extension
/// left behind (killed, or an older build), on its next foreground.
///
/// Swift only reads what Apple's frameworks tell about the file: when and where
/// it was made and by which app. Rust dates and names the note, moves the file
/// out of the inbox and writes the sidecar. Whichever process moves the file
/// first owns the note.
///
/// What the user adds in the app itself goes the same way (`add`).
public enum ShareInboxImport {
    /// The extension duplicates this path (it is `<App Group>/Wimm/ShareInbox`).
    public static func inboxDirectory() -> URL {
        StoragePaths.baseDirectory().appendingPathComponent("ShareInbox", isDirectory: true)
    }

    public enum Outcome: Equatable, Sendable {
        /// The note's primary file.
        case imported(URL)
        /// Not a type a note can hold; the inbox file was removed.
        case unsupported
        /// Another process took the file first (or it is gone).
        case taken
    }

    private struct Request: RustCoreRequest {
        struct Place: Encodable {
            let latitude: Double
            let longitude: Double
            let accuracy: Double?
        }

        let op = "share_import"
        let file: String
        let now: String
        let shared_at: String?
        let shot_at: String?
        let source_date: String?
        let source_app: String?
        let place: Place?
        let platform = NoteOrigin.currentPlatform
        let device = NoteOrigin.currentDevice
        var made: Made?
    }

    /// The core refuses a request without one of these fields, but for `written_at`.
    private struct Made: Encodable {
        let title: String
        let caption: String
        let is_whole_text: Bool
        let written_at: Double?
        let answers: [String: String]
    }

    /// A note the user adds in the app: a written or pasted text, a photo, a scan, a picked file.
    public struct Addition: Sendable {
        public var fileExtension: String
        public var title: String
        /// Stands for the text of a file that has none.
        public var caption = ""
        /// The user's own words: never cut, as a long picked file is in the card.
        public var isWholeText = false
        /// The user wrote the text here just now.
        public var isWritten = false
        /// The paragraph or question the note answers, for its `origin`.
        public var answers: [String: String] = [:]
        /// What a picked photo or video says of its making.
        public var original = MediaOrigin()
        /// Nothing else holds it (a photo just taken, a scan): when the note cannot be
        /// made, the file waits in the inbox for the app's next start.
        public var isOnlyCopy = false

        public init(fileExtension: String, title: String) {
            self.fileExtension = fileExtension
            self.title = title
        }
    }

    public struct NotAdded: LocalizedError, Equatable {
        public let code: String
        /// Where the file is safe in the inbox, to become a note later.
        public let waiting: URL?
        public var errorDescription: String? { "The note was not saved (\(code))." }
    }

    /// Files of `add` that are still on their way: the app's drain leaves them alone.
    private static let adding = OSAllocatedUnfairLock(initialState: Set<String>())

    public static func isBeingAdded(_ file: URL) -> Bool {
        let name = file.lastPathComponent
        return adding.withLock { $0.contains(name) }
    }

    /// Files are written here first, as the share extension does, so that no half-written
    /// one ever stands in the inbox.
    private static func stagingDirectory() -> URL {
        StoragePaths.baseDirectory().appendingPathComponent("ShareInboxTmp", isDirectory: true)
    }

    /// Makes one note of what `write` puts at the URL it is given. The note is
    /// there with its card, or not at all.
    public static func add(
        _ addition: Addition,
        into core: RustCore?,
        now: Date = Date(),
        write: @Sendable (URL) throws -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        let name = UUID().uuidString + "." + addition.fileExtension
        let staged = stagingDirectory().appendingPathComponent(name)
        let file = inboxDirectory().appendingPathComponent(name)
        let sidecar = URL(fileURLWithPath: file.path + NoteShareSource.inboxSidecarSuffix)
        let made = Made(title: addition.title, caption: addition.caption, is_whole_text: addition.isWholeText,
                        written_at: addition.isWritten ? now.timeIntervalSinceReferenceDate : nil,
                        answers: addition.answers)
        adding.withLock { _ = $0.insert(name) }
        defer { adding.withLock { _ = $0.remove(name) } }
        var isWritten = false
        do {
            for folder in [stagingDirectory(), inboxDirectory()] {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try write(staged)
            isWritten = true
            // All a later start needs, if this one is ended before the note is made.
            var waiting: [String: Any] = [
                "sharedAt": ISO8601.string(from: now),
                "made": try JSONSerialization.jsonObject(with: JSONEncoder().encode(made)),
            ]
            waiting["shotAt"] = addition.original.shotAt.map { ISO8601.string(from: $0) }
            waiting[NoteLocation.metadataKey] = addition.original.place?.sidecarValue
            // Not worth losing the file over: without it the note would lack its title.
            try? JSONSerialization.data(withJSONObject: waiting).write(to: sidecar, options: .atomic)
            try fm.moveItem(at: staged, to: file)
            guard let core else { throw NoteReadError(code: "no_core") }
            let reply: Reply = try core.call(Request(
                file: name, now: local(now), shared_at: nil, shot_at: addition.original.shotAt.map(local),
                source_date: nil, source_app: nil, place: place(addition.original.place),
                made: made))
            guard reply.outcome == "imported", let note = reply.file else { throw NoteReadError(code: reply.outcome) }
            return FileStore.recordingsDirectory().appendingPathComponent(note)
        } catch {
            if addition.isOnlyCopy, isWritten, !fm.fileExists(atPath: file.path) { try? fm.moveItem(at: staged, to: file) }
            let isWaiting = addition.isOnlyCopy && fm.fileExists(atPath: file.path)
            try? fm.removeItem(at: staged)
            if !isWaiting {
                try? fm.removeItem(at: file)
                try? fm.removeItem(at: sidecar)
            }
            let code = (error as? NoteReadError)?.code ?? "file"
            log("[Import] not_added code=\(code) waiting=\(isWaiting) error=\((error as NSError).domain) \((error as NSError).code)")
            throw NotAdded(code: code, waiting: isWaiting ? file : nil)
        }
    }

    /// Where the device was when it made a file that now waits in the inbox. Asked
    /// for at once: at the next start the device may be somewhere else.
    public static func stamp(_ location: NoteLocation, onWaiting file: URL) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let sidecar = URL(fileURLWithPath: file.path + NoteShareSource.inboxSidecarSuffix)
        var waiting: [String: Any] = [:]
        do {
            // What cannot be read is not replaced: it holds the note's title.
            guard let known = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any] else { return }
            waiting = known
        } catch CocoaError.fileReadNoSuchFile {
        } catch { return }
        waiting[NoteLocation.metadataKey] = location.sidecarValue
        try? JSONSerialization.data(withJSONObject: waiting).write(to: sidecar, options: .atomic)
    }

    private static func place(_ location: NoteLocation?) -> Request.Place? {
        location.map { .init(latitude: $0.latitude, longitude: $0.longitude, accuracy: $0.accuracy) }
    }

    private struct Reply: Decodable {
        let outcome: String
        let file: String?
    }

    /// Makes the note of `source`, a file in the inbox. When this fails the
    /// file is still there.
    public static func importFile(
        at source: URL,
        into core: RustCore,
        voiceMemosName: String = "Voice Memos",
        now: Date = Date()
    ) async throws -> Outcome {
        repairArchivedText(at: source)
        let sidecar = URL(fileURLWithPath: source.path + NoteShareSource.inboxSidecarSuffix)
        let inbox = (try? Data(contentsOf: sidecar))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        func date(_ key: String) -> Date? { (inbox[key] as? String).flatMap(ISO8601.parseEither) }
        let sharedAt = date("sharedAt")
        // Of what `add` left here, known only to its `.share.json`.
        let addedPlace = NoteLocation(sidecarValue: inbox[NoteLocation.metadataKey])
        let shotAt = await MediaOrigin.shotAt(fileAt: source) ?? date("shotAt")
        let findings = await ShareSourceInspector.inspect(source, voiceMemosName: voiceMemosName)
        let place = await MediaLocation.read(fileAt: source)
        let reply: Reply = try core.call(Request(
            file: source.lastPathComponent,
            now: local(now),
            shared_at: sharedAt.map(local),
            shot_at: shotAt.map(local),
            // In UTC: the offsets of long ago have seconds, which Rust does not read.
            source_date: findings.date.map { ISO8601.string(from: $0) },
            source_app: findings.app,
            place: Self.place(place)))
        switch (reply.outcome, reply.file) {
        case ("imported", let name?):
            let note = FileStore.recordingsDirectory().appendingPathComponent(name)
            if let addedPlace { NoteLocation.stamp(addedPlace, for: note) }
            return .imported(note)
        case ("unsupported", _): return .unsupported
        case ("taken", _): return .taken
        default: throw NoteReadError(code: "bad_reply")
        }
    }

    /// With the offset the iPhone's time zone has at that date: the note's file
    /// name carries local time, and Rust may not find the zone in an extension.
    private static func local(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    /// Older share-extension builds saved a chat app's shared text (WhatsApp,
    /// Telegram) as its file representation: a keyed-archived NSString in a
    /// `.txt`. Turn such an inbox file back into UTF-8 text before it becomes
    /// a note. Mirrors `SharedText.decode` in the extension.
    static func repairArchivedText(at url: URL) {
        guard AttachmentTypeHelper.textExtensions.contains(url.pathExtension.lowercased()),
              let data = try? Data(contentsOf: url),
              data.starts(with: Array("bplist00".utf8))
        else { return }
        let classes: [AnyClass] = [NSString.self, NSAttributedString.self]
        let object = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: data)
        guard let text = (object as? String) ?? (object as? NSAttributedString)?.string else { return }
        try? Data(text.utf8).write(to: url, options: .atomic)
    }
}
