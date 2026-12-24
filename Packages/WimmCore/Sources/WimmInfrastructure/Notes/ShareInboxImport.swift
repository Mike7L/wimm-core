import Foundation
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
    }

    /// What Rust cannot tell alone: which offset the zone had when the file was shared.
    private struct Inbox: Decodable {
        let sharedAt: String?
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
        let inbox = (try? Data(contentsOf: sidecar)).flatMap { try? JSONDecoder().decode(Inbox.self, from: $0) }
        let shotAt = await MediaOrigin.shotAt(fileAt: source)
        let findings = await ShareSourceInspector.inspect(source, voiceMemosName: voiceMemosName)
        let place = await MediaLocation.read(fileAt: source)
        let reply: Reply = try core.call(Request(
            file: source.lastPathComponent,
            now: local(now),
            shared_at: inbox?.sharedAt.flatMap(ISO8601.parseEither).map(local),
            shot_at: shotAt.map(local),
            // In UTC: the offsets of long ago have seconds, which Rust does not read.
            source_date: findings.date.map { ISO8601.string(from: $0) },
            source_app: findings.app,
            place: place.map { .init(latitude: $0.latitude, longitude: $0.longitude, accuracy: $0.accuracy) }))
        switch (reply.outcome, reply.file) {
        case ("imported", let name?): return .imported(FileStore.recordingsDirectory().appendingPathComponent(name))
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
