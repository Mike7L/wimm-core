#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ImageIO
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// Standalone imports from the home screen: camera shots, gallery media,
/// files and clipboard content become individual journal items.
extension AppState {
    enum PasteOutcome {
        case imported
        case empty
    }

    /// Saves a written entry as the same .txt anchor and note card used by
    /// imported text, then publishes it locally before starting cloud sync.
    /// `anchor`: a reply from the document or the feed (screens 9, 10).
    @discardableResult
    func createTextNote(_ text: String, anchor: DocumentReplyAnchor? = nil) async throws -> URL? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }

        try FileStore.ensureDirectoryExists()
        let allocation = Self.uniqueImportURL(fileExtension: "txt")
        let url = allocation.url
        try Data(body.utf8).write(to: url, options: .atomic)
        allocation.identity.persist(for: url)

        do {
            try RecordingMetadata(
                recordingURL: url,
                transcription: body,
                duration: 0,
                timestamp: Date(),
                isComplete: true
            ).save()
            NoteOrigin.stamp(url)
            try anchor?.stamp(url)
            DeviceLocation.stampCurrent(for: url)
            let card = NoteCard(
                note_file: url.lastPathComponent,
                lang: nil,
                title: Self.extractTitle(from: body),
                summary: body,
                refined_text: body,
                refined_edited_at: Date()
            )
            NoteMeta.upsertNoteCard(for: url, card: card, lang: nil)
            await publishRecording(at: url)
            scheduleRecordingSync(for: url)
            return url
        } catch {
            await TrashRepository().moveToTrash(file: url)
            throw error
        }
    }

    /// Each image becomes its own note (one note = one media). Returns the
    /// new notes' files, in order.
    ///
    /// `originals` nil: the images were shot just now (camera), so each note
    /// gets the device's position and today's date. Otherwise it holds, per
    /// image, what the picked original says (`MediaOrigin`): re-encoding drops
    /// the file's EXIF, and neither the import place nor the import time is
    /// where or when a library photo was taken. The note is dated by the
    /// shooting time; `addedAt` keeps the import moment.
    @discardableResult
    func importImages(_ images: [UIImage], quality: Double = 0.85, originals: [MediaOrigin]? = nil) async -> [URL] {
        guard !images.isEmpty else { return [] }
        var saved: [URL] = []
        for (index, image) in images.enumerated() {
            // Encoding and writing are pure and take a noticeable moment per photo: off the
            // main actor. Naming, identity and the sidecar stay here, in the same order.
            let encoded = await Task.detached(priority: .userInitiated) {
                AppState.encodeImage(image, quality: quality)
            }.value
            guard let (data, ext) = encoded else { continue }
            let original = originals.map { $0.indices.contains(index) ? $0[index] : MediaOrigin() }
            let allocation = Self.uniqueImportURL(fileExtension: ext, createdAt: original?.shotAt)
            let destination = allocation.url
            do {
                try await Task.detached(priority: .userInitiated) {
                    try data.write(to: destination, options: .atomic)
                }.value
                allocation.identity.persist(for: destination)
                await persistImport(
                    fileURL: destination,
                    transcription: L10n.iOS.Capture.photo,
                    title: L10n.iOS.Capture.photo,
                    summary: "",
                    place: original.map { .known($0.place) } ?? .device
                )
                saved.append(destination)
            } catch {
                print("[QuickImport] Failed to save image: \(error)")
            }
        }
        await loadRecordings()
        return saved
    }

    /// Takes the PDF produced by the VisionKit document scanner and files it as
    /// a standalone journal item. The scanner writes into a temp directory, so
    /// the file is moved rather than copied.
    @discardableResult
    func importScannedDocument(_ sourceURL: URL) async -> URL? {
        let allocation = Self.uniqueImportURL(fileExtension: sourceURL.pathExtension.isEmpty ? "pdf" : sourceURL.pathExtension)
        let destination = allocation.url
        do {
            try FileManager.default.moveItem(at: sourceURL, to: destination)
            allocation.identity.persist(for: destination)
            await persistImport(
                fileURL: destination,
                transcription: "",
                title: L10n.iOS.Recording.scannedDocument,
                summary: "",
                place: .device
            )
        } catch {
            print("[QuickImport] Failed to save scan: \(error)")
            await loadRecordings()
            return nil
        }
        await loadRecordings()
        return destination
    }

    /// Copies picked files into the recordings directory. Returns false when
    /// at least one file had an unsupported type and was skipped.
    func importFiles(_ urls: [URL]) async -> Bool {
        var allSupported = true
        for source in urls {
            let accessed = source.startAccessingSecurityScopedResource()
            defer {
                if accessed { source.stopAccessingSecurityScopedResource() }
            }

            let ext = source.pathExtension.lowercased()
            guard FileStore.supportedAudioExtensions.contains(ext)
                || FileStore.supportedDocumentExtensions.contains(ext)
            else {
                allSupported = false
                continue
            }

            let allocation = Self.uniqueImportURL(fileExtension: ext, createdAt: await MediaOrigin.shotAt(fileAt: source))
            let destination = allocation.url
            do {
                try FileManager.default.copyItem(at: source, to: destination)
                allocation.identity.persist(for: destination)
                let text = Self.textPayload(at: destination)
                await persistImport(
                    fileURL: destination,
                    transcription: text,
                    title: source.deletingPathExtension().lastPathComponent,
                    summary: text
                )
            } catch {
                print("[QuickImport] Failed to copy \(source.lastPathComponent): \(error)")
            }
        }
        await loadRecordings()
        return allSupported
    }

    /// Files dropped by the share extension (Voice Memos, Photos, Files,
    /// shared links etc.) land here;
    /// drained on launch and on every foreground activation. The extension
    /// duplicates this path — keep in sync with ShareViewController.
    static func shareInboxDirectory() -> URL {
        StoragePaths.baseDirectory().appendingPathComponent("ShareInbox", isDirectory: true)
    }

    func drainShareInbox() async {
        guard !shareInboxDrainInFlight else { return }
        shareInboxDrainInFlight = true
        defer { shareInboxDrainInFlight = false }

        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(
            at: Self.shareInboxDirectory(), includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty else { return }

        let sidecarSuffix = NoteShareSource.inboxSidecarSuffix
        var imported = false
        for source in files where !source.lastPathComponent.hasSuffix(sidecarSuffix) {
            let ext = source.pathExtension.lowercased()
            guard FileStore.supportedAudioExtensions.contains(ext)
                || FileStore.supportedDocumentExtensions.contains(ext)
            else {
                // Drop unsupported leftovers so they aren't re-scanned forever.
                try? fm.removeItem(at: source)
                continue
            }
            Self.repairArchivedText(at: source)
            let allocation = Self.uniqueImportURL(fileExtension: ext, createdAt: await MediaOrigin.shotAt(fileAt: source))
            let destination = allocation.url
            do {
                try fm.moveItem(at: source, to: destination)
                allocation.identity.persist(for: destination)
                // Before persistImport, so the first sync already carries it.
                await stampShareSource(
                    for: destination,
                    inboxSidecar: URL(fileURLWithPath: source.path + sidecarSuffix)
                )
                let text = Self.textPayload(at: destination)
                await persistImport(
                    fileURL: destination,
                    transcription: text,
                    title: source.deletingPathExtension().lastPathComponent,
                    summary: text
                )
                imported = true
            } catch {
                print("[ShareInbox] Failed to import \(source.lastPathComponent): \(error)")
            }
        }
        // A sidecar whose file never arrived (the extension was killed between
        // the two moves) would otherwise sit here forever. Young ones may still
        // be waiting for their file.
        for sidecar in files where sidecar.lastPathComponent.hasSuffix(sidecarSuffix) {
            let primary = String(sidecar.path.dropLast(sidecarSuffix.count))
            guard !fm.fileExists(atPath: primary) else { continue }
            let modified = (try? sidecar.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(modified) > 600 {
                try? fm.removeItem(at: sidecar)
            }
        }
        if imported { await loadRecordings() }
    }

    /// Records where a shared item came from and when the original was made
    /// (`NoteShareSource`), from the extension's sidecar plus the file's own
    /// metadata. The sidecar is consumed either way.
    private func stampShareSource(for fileURL: URL, inboxSidecar: URL) async {
        defer { try? FileManager.default.removeItem(at: inboxSidecar) }
        let inbox = (try? Data(contentsOf: inboxSidecar))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let findings = await ShareSourceInspector.inspect(fileURL)
        let source = NoteShareSource(
            inbox: inbox,
            embeddedDate: findings.date,
            embeddedApp: findings.app
        )
        guard !source.isEmpty else { return }
        FileStore.upsertMetadata(
            for: fileURL,
            updates: [NoteShareSource.metadataKey: source.metadataValue]
        )
    }

    func importPasteboard() async -> PasteOutcome {
        let pasteboard = UIPasteboard.general

        if let images = pasteboard.images, !images.isEmpty {
            await importImages(images)
            return .imported
        }

        let text = (pasteboard.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            let allocation = Self.uniqueImportURL(fileExtension: "txt")
            let destination = allocation.url
            do {
                try Data(text.utf8).write(to: destination, options: .atomic)
                allocation.identity.persist(for: destination)
                await persistImport(
                    fileURL: destination,
                    transcription: text,
                    title: Self.extractTitle(from: text),
                    summary: text,
                    place: .device
                )
            } catch {
                print("[QuickImport] Failed to save pasted text: \(error)")
            }
            await loadRecordings()
            return .imported
        }

        return .empty
    }

    // MARK: - Shared plumbing

    /// Where an imported note's place comes from.
    enum ImportPlace {
        /// Made on this device just now.
        case device
        /// Already read from the original; nil = it has none.
        case known(NoteLocation?)
        /// The file's own tag (photo EXIF, video location), or none.
        case file
    }

    private func persistImport(fileURL: URL, transcription: String, title: String, summary: String,
                               place: ImportPlace = .file) async {
        let meta = RecordingMetadata(
            recordingURL: fileURL,
            transcription: transcription,
            duration: 0,
            timestamp: Date(),
            isComplete: true
        )
        do {
            try meta.save()
        } catch {
            print("[QuickImport] Failed to save metadata for \(fileURL.lastPathComponent): \(error)")
        }
        NoteOrigin.stamp(fileURL)
        NoteAddedDate.stamp(fileURL)
        // Before the upload below, so the first sync usually carries it.
        switch place {
        case .device:
            if let location = await DeviceLocation.shared.current() { NoteLocation.stamp(location, for: fileURL) }
        case .known(let location):
            if let location { NoteLocation.stamp(location, for: fileURL) }
        case .file:
            if let location = await MediaLocation.read(fileAt: fileURL) { NoteLocation.stamp(location, for: fileURL) }
        }

        let card = NoteCard(
            note_file: fileURL.lastPathComponent,
            lang: nil,
            title: title,
            summary: summary,
            refined_text: summary.isEmpty ? nil : summary
        )
        NoteMeta.upsertNoteCard(for: fileURL, card: card, lang: nil)
        // Upload in the background so the journal list refreshes as soon as
        // the file is on disk instead of waiting for the network round-trip.
        Task { await self.enqueueSync(for: fileURL) }
    }

    /// `createdAt` is the note's date: when an imported photo or video was
    /// shot, else now.
    private static func uniqueImportURL(
        fileExtension: String,
        createdAt: Date? = nil
    ) -> (url: URL, identity: RecordingIdentity) {
        let identity = RecordingIdentity(createdAt: createdAt ?? Date())
        return (
            FileStore.newRecordingURL(identity: identity, extension: fileExtension),
            identity
        )
    }

    /// Plain-text imports (shared links, notes, .md/.csv/.log files) carry their
    /// own content — surface it right away instead of leaving an empty note
    /// until some later pass fills it in. Binary formats return "".
    private static func textPayload(at url: URL) -> String {
        guard AttachmentTypeHelper.textExtensions.contains(url.pathExtension.lowercased()),
              let raw = try? String(contentsOf: url, encoding: .utf8)
        else {
            return ""
        }
        return String(raw.prefix(Self.textPayloadLimit))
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

    /// Long logs would otherwise be duplicated wholesale into the note card.
    private static let textPayloadLimit = 20_000

    private static func extractTitle(from text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "Note" }
        let sentence = normalized.split(whereSeparator: { ".!?".contains($0) }).first.map(String.init) ?? normalized
        let title = String(sentence.prefix(40)).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Note" : title
    }

    nonisolated private static func encodeImage(_ image: UIImage, quality: Double) -> (data: Data, ext: String)? {
        if let heic = heicData(for: image, quality: quality) {
            return (heic, "heic")
        }
        if let jpeg = image.jpegData(compressionQuality: quality) {
            return (jpeg, "jpg")
        }
        return nil
    }

    nonisolated private static func heicData(for image: UIImage, quality: Double) -> Data? {
        guard let cgImage = image.cgImage else { return nil }
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil)
        else {
            return nil
        }
        // `cgImage` holds the sensor pixels; the rotation lives only in
        // `imageOrientation`, so it must be written as the file's orientation
        // tag or the photo shows up sideways.
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyOrientation: CGImagePropertyOrientation(image.imageOrientation).rawValue
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

extension CGImagePropertyOrientation {
    init(_ orientation: UIImage.Orientation) {
        switch orientation {
        case .up: self = .up
        case .upMirrored: self = .upMirrored
        case .down: self = .down
        case .downMirrored: self = .downMirrored
        case .left: self = .left
        case .leftMirrored: self = .leftMirrored
        case .right: self = .right
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}
#endif
