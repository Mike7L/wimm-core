import Foundation
import WimmDomain
import WimmInfrastructure

/// Reads the text of image notes (a HUD screenshot, a pasted or synced
/// picture) with on-device Vision, one at a time, right after the note is
/// saved and for recent ones some time after launch (the app delegate runs
/// the sweep once live text is ready). Nothing leaves the Mac, so private
/// mode does not stop it. The result goes through
/// `NoteOCRStore.saveDocumentOCR`, as `wimm-cli ocr --apply` does; a
/// picture with no text gets an empty `ocr` entry, so it is not read again.
@MainActor
final class StudioImageTextCatchUp {
    /// Called with each note that got its text, so the library can refresh it.
    var onNoteRecognized: (@MainActor @Sendable (URL) -> Void)?

    private var pending: [URL] = []
    private var running = false

    /// Image notes older than this are not swept in after launch.
    nonisolated static let sweepDays = StudioTranscriptCatchUp.sweepDays

    func recognize(_ files: [URL]) {
        let fresh = files.filter { file in
            Self.needsText(file)
                && !pending.contains { $0.standardizedFileURL == file.standardizedFileURL }
        }
        guard !fresh.isEmpty else { return }
        pending += fresh
        run()
    }

    /// Waits while `busy` holds, at most until `deadline`. It polls a flag and never awaits
    /// the work itself: an awaited preload that never ends would hold the sweep for good.
    static func wait(while busy: () -> Bool, until deadline: ContinuousClock.Instant,
                     poll: Duration = .seconds(5)) async {
        while busy(), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: poll) } catch { return }
        }
    }

    /// Recent image notes that were never read, queued newest first. Returns once the
    /// folder has been listed, so a caller can run its sweeps one after another.
    func sweep() async {
        recognize(await Self.listUnreadRecentImages())
    }

    /// Async, so the listing runs off the main actor at the caller's priority.
    private nonisolated static func listUnreadRecentImages() async -> [URL] {
        unreadRecentImages(in: [FileStore.recordingsDirectory(), FileStore.legacyRecordingsDirectory()])
    }

    /// Lists names, not URLs: the folder holds every note, sidecar and derived file (tens
    /// of thousands), and only the files of the last `sweepDays` days are looked at. Among
    /// those the library's own rule, not this sweep, decides what a note is: a recording's
    /// screenshot or a PDF preview shares its base name and is not one. The files of one
    /// note share the date in their names, so a note is in the window whole or not at all.
    nonisolated static func unreadRecentImages(in directories: [URL], now: Date = Date()) -> [URL] {
        let cutoff = now.addingTimeInterval(-Double(sweepDays) * 86_400)
        // A coarse cut on the day in the name, two days wide of the window so that no time
        // zone can make it drop a file the exact check below would keep.
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone.gmt
        day.dateFormat = "yyyy-MM-dd"
        let earliest = "Wimm_" + day.string(from: cutoff.addingTimeInterval(-2 * 86_400))
        var seen = Set<String>()
        var recent: [URL] = []
        // The library folder first: its file wins over a same-named one in the legacy folder.
        for directory in directories {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where name.hasPrefix("Wimm_") && name >= earliest && seen.insert(name).inserted {
                let file = directory.appendingPathComponent(name)
                if let date = FileStore.recordingDateFromFileName(file), date >= cutoff { recent.append(file) }
            }
        }
        return FileRepository.noteFiles(in: recent).values
            .filter { needsText($0) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// `needsText(file:meta:)` with the sidecar read only for an image: most
    /// notes are audio or text, and their sidecars need not be read or parsed.
    nonisolated static func needsText(_ file: URL) -> Bool {
        isImage(file) && needsText(file: file, meta: StudioTranscriptCatchUp.sidecar(of: file))
    }

    nonisolated static func isImage(_ file: URL) -> Bool {
        DocumentImporter.imageExtensions.contains(file.pathExtension.lowercased())
    }

    private nonisolated static let placeholderCaptions: Set<String> = [
        "foto", "photo", "фото", "image", "bild", "изображение",
        "screenshot", "скриншот", "bildschirmfoto",
    ]

    /// An image note with no recognition result and no text of its own yet.
    nonisolated static func needsText(file: URL, meta: [String: Any]) -> Bool {
        guard isImage(file), meta["ocr"] == nil else { return false }
        let texts = [
            meta[MetadataKey.transcription.rawValue] as? String,
            (meta[MetadataKey.transcription.rawValue] as? [String: Any])?["transcript"] as? String,
            (meta["document"] as? [String: Any])?["text"] as? String,
        ]
        return texts.allSatisfy { raw in
            let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || placeholderCaptions.contains(trimmed.lowercased())
        }
    }

    private func run() {
        guard !running, !pending.isEmpty else { return }
        running = true
        let file = pending.removeFirst()
        let notify = onNoteRecognized
        Task.detached(priority: .utility) { [weak self] in
            if await Self.read(file), let notify { await MainActor.run { notify(file) } }
            await self?.finished()
        }
    }

    private func finished() {
        running = false
        run()
    }

    /// True when the sidecar was written.
    private nonisolated static func read(_ file: URL) async -> Bool {
        let name = file.lastPathComponent
        // The note may have been read or deleted while it waited its turn.
        guard FileManager.default.fileExists(atPath: file.path), needsText(file) else { return false }
        let startedAt = Date()
        do {
            let extraction = try await DocumentImporter(ocrEngine: .vision).extractDocumentText(for: file)
            let text = (extraction?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            await NoteOCRStore.saveDocumentOCR(
                for: file, text: text,
                provider: extraction?.provider ?? TextExtractionProvider.vision,
                model: extraction?.model ?? "VNRecognizeText",
                startedAt: startedAt)
            log("[ImageText] \(name): \(text.isEmpty ? "no text" : "\(text.count) chars")")
            return true
        } catch {
            log("[ImageText] \(name): FAILED \(error.localizedDescription)")
            return false
        }
    }
}
