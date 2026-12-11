import Foundation
import WimmDomain

/// Turns one file the iPhone share extension dropped into `ShareInbox/` into
/// a note. The share extension runs it right away (and then sends the note
/// to iCloud itself, `ShareUploadHandoff`); the app runs it for anything the
/// extension left behind (killed, or an older build), on its next foreground.
///
/// Claiming is the move out of the inbox: whichever process moves the file
/// first owns the note, the other one finds the file gone and skips it.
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

    /// Moves `source` (a file in the inbox) into the library and writes its
    /// sidecar: share source, origin, added date, place from the file, card.
    ///
    /// The note's date is when the original was made (a photo's or video's
    /// shooting time), else the moment it was shared, `sharedAt` from the
    /// extension's `.share.json` — not when an app got round to the inbox.
    /// `addedAt` and the sidecar timestamp are the moment it was shared.
    public static func importFile(
        at source: URL,
        voiceMemosName: String = "Voice Memos",
        now: Date = Date()
    ) async throws -> Outcome {
        let fm = FileManager.default
        let ext = source.pathExtension.lowercased()
        let inboxSidecar = URL(fileURLWithPath: source.path + NoteShareSource.inboxSidecarSuffix)
        guard FileStore.supportedAudioExtensions.contains(ext)
            || FileStore.supportedDocumentExtensions.contains(ext)
        else {
            // Drop unsupported leftovers so they aren't re-scanned forever.
            try? fm.removeItem(at: source)
            try? fm.removeItem(at: inboxSidecar)
            return .unsupported
        }
        guard fm.fileExists(atPath: source.path) else { return .taken }

        let inbox = (try? Data(contentsOf: inboxSidecar))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let sharedAt = (inbox[NoteShareSource.InboxKey.sharedAt] as? String)
            .flatMap { ISO8601.parseEither($0) }
        // A share stamp from the future (a wrong clock) never dates a note.
        let addedAt = min(sharedAt ?? now, now)

        repairArchivedText(at: source)
        let shotAt = await MediaOrigin.shotAt(fileAt: source)
        let identity = RecordingIdentity(createdAt: shotAt ?? addedAt)
        try FileStore.ensureDirectoryExists()
        let destination = FileStore.newRecordingURL(identity: identity, extension: ext)
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            if !fm.fileExists(atPath: source.path) { return .taken }
            throw error
        }
        identity.persist(for: destination)

        // Before anything uploads, so the first sync already carries it.
        let findings = await ShareSourceInspector.inspect(destination, voiceMemosName: voiceMemosName)
        let shareSource = NoteShareSource(inbox: inbox, embeddedDate: findings.date, embeddedApp: findings.app)
        if !shareSource.isEmpty {
            FileStore.upsertMetadata(for: destination, updates: [NoteShareSource.metadataKey: shareSource.metadataValue])
        }
        try? fm.removeItem(at: inboxSidecar)

        let text = textPayload(at: destination)
        do {
            try RecordingMetadata(
                recordingURL: destination,
                transcription: text,
                duration: 0,
                timestamp: addedAt,
                isComplete: true
            ).save()
        } catch {
            log("[ShareInbox] metadata not saved for \(destination.lastPathComponent): \(error)")
        }
        NoteOrigin.stamp(destination)
        NoteAddedDate.stamp(destination, at: addedAt)
        if let location = await MediaLocation.read(fileAt: destination) {
            NoteLocation.stamp(location, for: destination)
        }
        let card = NoteCard(
            note_file: destination.lastPathComponent,
            lang: nil,
            title: source.deletingPathExtension().lastPathComponent,
            summary: text,
            refined_text: text.isEmpty ? nil : text
        )
        NoteMeta.upsertNoteCard(for: destination, card: card, lang: nil)
        return .imported(destination)
    }

    /// Plain-text imports (shared links, notes, .md/.csv/.log files) carry
    /// their own content — surface it right away instead of leaving an empty
    /// note until some later pass fills it in. Binary formats return "".
    public static func textPayload(at url: URL) -> String {
        guard AttachmentTypeHelper.textExtensions.contains(url.pathExtension.lowercased()),
              let raw = try? String(contentsOf: url, encoding: .utf8)
        else {
            return ""
        }
        return String(raw.prefix(textPayloadLimit))
    }

    /// Long logs would otherwise be duplicated wholesale into the note card.
    static let textPayloadLimit = 20_000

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
