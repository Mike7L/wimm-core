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
        case failed(String)
    }

    /// What became of the items of one import.
    struct ImportResult {
        /// The new notes' files, in order.
        var saved: [URL] = []
        /// For the user, when an item was skipped or not saved.
        var problem: String?
    }

    /// Saves a written entry as the same .txt anchor and note card used by
    /// imported text, then publishes it locally before starting cloud sync.
    /// `anchor`: a reply from the document or the feed (screens 9, 10).
    @discardableResult
    func createTextNote(_ text: String, anchor: DocumentReplyAnchor? = nil) async throws -> URL? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }

        var note = ShareInboxImport.Addition(fileExtension: "txt", title: Self.extractTitle(from: body))
        note.isWholeText = true
        note.isWritten = true
        note.answers = anchor?.originFields ?? [:]
        let url: URL
        do {
            url = try await add(note) { try Data(body.utf8).write(to: $0, options: .atomic) }
        } catch {
            throw NoteNotAdded(errorDescription: Self.problem(error))
        }
        DeviceLocation.stampCurrent(for: url)
        await recordingList.publish(at: url)
        scheduleRecordingSync(for: url)
        return url
    }

    /// Each image becomes its own note (one note = one media).
    ///
    /// `originals` nil: the images were shot just now (camera), so each note
    /// gets the device's position and today's date. Otherwise it holds, per
    /// image, what the picked original says (`MediaOrigin`): re-encoding drops
    /// the file's EXIF, and neither the import place nor the import time is
    /// where or when a library photo was taken. The note is dated by the
    /// shooting time; `addedAt` keeps the import moment.
    @discardableResult
    func importImages(_ images: [UIImage], quality: Double = 0.85, originals: [MediaOrigin]? = nil) async -> ImportResult {
        var result = ImportResult()
        guard !images.isEmpty else { return result }
        for (index, image) in images.enumerated() {
            // Encoding takes a noticeable moment per photo: off the main actor.
            let encoded = await Task.detached(priority: .userInitiated) {
                AppState.encodeImage(image, quality: quality)
            }.value
            guard let (data, ext) = encoded else {
                result.problem = L10n.iOS.Error.notSaved
                continue
            }
            var note = ShareInboxImport.Addition(fileExtension: ext, title: L10n.iOS.Capture.photo)
            note.caption = L10n.iOS.Capture.photo
            if let originals {
                note.original = originals.indices.contains(index) ? originals[index] : MediaOrigin()
            } else {
                note.isOnlyCopy = true
            }
            do {
                let url = try await add(note) { try data.write(to: $0, options: .atomic) }
                result.saved.append(url)
                sync(url, madeHere: originals == nil)
            } catch {
                placeWaiting(error)
                result.problem = Self.problem(error)
            }
        }
        await recordingList.reload()
        return result
    }

    /// Takes the PDF produced by the VisionKit document scanner and files it as
    /// a standalone journal item. The scanner writes into a temp directory, so
    /// the file is moved rather than copied.
    @discardableResult
    func importScannedDocument(_ sourceURL: URL) async -> ImportResult {
        var result = ImportResult()
        var note = ShareInboxImport.Addition(
            fileExtension: sourceURL.pathExtension.isEmpty ? "pdf" : sourceURL.pathExtension,
            title: L10n.iOS.Recording.scannedDocument)
        note.isOnlyCopy = true
        do {
            let url = try await add(note) { try FileManager.default.moveItem(at: sourceURL, to: $0) }
            result.saved.append(url)
            sync(url, madeHere: true)
        } catch {
            placeWaiting(error)
            result.problem = Self.problem(error)
        }
        await recordingList.reload()
        return result
    }

    /// Copies picked files into the recordings directory. Files of an
    /// unsupported type are skipped.
    func importFiles(_ urls: [URL]) async -> ImportResult {
        var result = ImportResult()
        for source in urls {
            let accessed = source.startAccessingSecurityScopedResource()
            defer {
                if accessed { source.stopAccessingSecurityScopedResource() }
            }

            let ext = source.pathExtension.lowercased()
            guard FileStore.supportedAudioExtensions.contains(ext)
                || FileStore.supportedDocumentExtensions.contains(ext)
            else {
                result.problem = result.problem ?? L10n.iOS.Error.unsupportedFile
                continue
            }

            var note = ShareInboxImport.Addition(
                fileExtension: ext, title: source.deletingPathExtension().lastPathComponent)
            note.original = MediaOrigin(place: await MediaLocation.read(fileAt: source),
                                        shotAt: await MediaOrigin.shotAt(fileAt: source))
            do {
                let url = try await add(note) { try FileManager.default.copyItem(at: source, to: $0) }
                result.saved.append(url)
                sync(url, madeHere: false)
            } catch {
                result.problem = Self.problem(error)
            }
        }
        await recordingList.reload()
        return result
    }

    /// Files dropped by the share extension (Voice Memos, Photos, Files,
    /// shared links etc.) land in `ShareInboxImport.inboxDirectory()`. The
    /// extension imports and sends them itself; what it left behind (killed,
    /// offline import failure, an older build) is drained here on launch and
    /// on every foreground activation, like a photo or scan `add` could not save.
    func drainShareInbox() async {
        // The simulator has no Rust core: there the files wait in the inbox.
        guard !shareInboxDrainInFlight, let core = RustCore.shared else { return }
        shareInboxDrainInFlight = true
        defer { shareInboxDrainInFlight = false }

        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(
            at: ShareInboxImport.inboxDirectory(), includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty else { return }

        let sidecarSuffix = NoteShareSource.inboxSidecarSuffix
        var imported = false
        for source in files where !source.lastPathComponent.hasSuffix(sidecarSuffix)
            && !ShareInboxImport.isBeingAdded(source) {
            do {
                let outcome = try await ShareInboxImport.importFile(
                    at: source, into: core, voiceMemosName: L10n.iOS.Recording.sourceVoiceMemos)
                guard case .imported(let note) = outcome else { continue }
                imported = true
                // Upload in the background so the journal list refreshes as soon as
                // the file is on disk instead of waiting for the network round-trip.
                Task { await self.enqueueSync(for: note) }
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
        if imported { await recordingList.reload() }
    }

    func importPasteboard() async -> PasteOutcome {
        let pasteboard = UIPasteboard.general

        if let images = pasteboard.images, !images.isEmpty {
            let result = await importImages(images)
            return result.problem.map(PasteOutcome.failed) ?? .imported
        }

        let text = (pasteboard.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        var note = ShareInboxImport.Addition(fileExtension: "txt", title: Self.extractTitle(from: text))
        note.isWholeText = true
        do {
            let url = try await add(note) { try Data(text.utf8).write(to: $0, options: .atomic) }
            sync(url, madeHere: true)
        } catch {
            return .failed(Self.problem(error))
        }
        await recordingList.reload()
        return .imported
    }

    // MARK: - Shared plumbing

    /// Rust names the note and writes it with its card (`share_import.rs`), off the main actor.
    private func add(_ note: ShareInboxImport.Addition,
                     write: @escaping @Sendable (URL) throws -> Void) async throws -> URL {
        let core = importCore
        return try await Task.detached(priority: .userInitiated) {
            try await ShareInboxImport.add(note, into: core, write: write)
        }.value
    }

    /// Uploads in the background so the journal list refreshes as soon as the
    /// file is on disk. A note `madeHere` first gets the device's position, so
    /// the first sync usually carries it.
    private func sync(_ url: URL, madeHere: Bool) {
        Task {
            if madeHere, let location = await DeviceLocation.shared.current() { NoteLocation.stamp(location, for: url) }
            await self.enqueueSync(for: url)
        }
    }

    /// A photo just taken or a scan that has to wait still gets the place it was made at.
    private func placeWaiting(_ error: Error) {
        guard let file = (error as? ShareInboxImport.NotAdded)?.waiting else { return }
        Task {
            guard let location = await DeviceLocation.shared.current() else { return }
            ShareInboxImport.stamp(location, onWaiting: file)
        }
    }

    private struct NoteNotAdded: LocalizedError {
        let errorDescription: String?
    }

    private static func problem(_ error: Error) -> String {
        (error as? ShareInboxImport.NotAdded)?.waiting != nil ? L10n.iOS.Error.savedLater : L10n.iOS.Error.notSaved
    }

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
