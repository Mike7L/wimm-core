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

    /// Whether a picture still lacks its text is asked when its turn comes.
    func recognize(_ files: [URL]) {
        let fresh = files.filter { file in
            DocumentImporter.imageExtensions.contains(file.pathExtension.lowercased())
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
        recognize(await StudioCatchUps.notesWithoutText("pictures"))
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
        guard FileManager.default.fileExists(atPath: file.path),
              await !StudioCatchUps.notesWithoutText("pictures", among: [file]).isEmpty else { return false }
        let startedAt = Date()
        do {
            let extraction = try await DocumentImporter(ocrEngine: .vision).extractDocumentText(for: file)
            let text = (extraction?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            try NoteOCRStore.saveDocumentOCR(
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
