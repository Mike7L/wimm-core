import Foundation
import WimmDomain

/// Handles transcript, OCR, and text content extraction.
public actor TranscriptRepository: TranscriptRepositoryProtocol {

    public init() {}

    public private(set) var sidecarReadCount = 0

    // MARK: - Transcripts

    public func transcriptText(for file: URL) -> String? {
        // The body by the shared resolver; a text note's body is its file.
        // Only spoken/typed text counts here, not a document extraction.
        let content = NoteContent.load(anchor: file, sidecar: metadata(for: file))
        switch content.bodySource {
        case .typedFile, .transcript, .legacyTranscript: return content.body
        case .documentText: return content.kind == .text ? content.body : nil
        case nil: return nil
        }
    }

    /// The on-device streaming hypothesis captured while recording, when one
    /// exists. Kept alongside the cloud transcript as secondary evidence for
    /// the refine pass; absent for imports and file-based notes, and while the
    /// realtime text is itself the transcript (an iPhone note no file run has
    /// replaced yet), since a second copy of the same text is no evidence.
    public func localTranscriptText(for file: URL) -> String? {
        guard let transcription = TranscriptRuns.transcription(fromSidecar: metadata(for: file)),
              !TranscriptRuns.isRealtimeCopy(transcription) else { return nil }
        return TranscriptRuns.realtime(in: transcription)
    }

    /// Returns the best available text representation for the given file.
    /// Audio prefers transcription metadata; documents prefer document.text / OCR metadata; attachments are a fallback.
    public func textOfRecord(for file: URL) -> String? {
        // Text and audio: the shared resolver's body. Other kinds keep this
        // method's evidence order (document.text, OCR, attachments, transcript)
        // — it differs from the resolver's and is an open question in the doc.
        let content = NoteContent.load(anchor: file, sidecar: metadata(for: file))
        if content.kind == .text || content.kind == .audio {
            return content.body
        }

        let meta = metadata(for: file)
        if let doc = meta["document"] as? [String: Any],
           let text = (doc["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }

        if let ocr = meta["ocr"] as? [String: Any],
           let text = (ocr["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }

        let fallback = transcriptText(for: file)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (fallback?.isEmpty == false) ? fallback : nil
    }

    // MARK: - Mutations

    public func updateTranscriptText(text: String, duration: Double, to file: URL) throws {
        try FileStore.tryMutateTranscription(
            for: file,
            removingMetadataKeys: Self.failureKeys
        ) { transcription in
            try Self.store(text, duration: duration, in: &transcription)
            return true
        }
    }

    /// Sidecar keys of a failed run, removed once a text is stored.
    static let failureKeys: Set<String> = ["transcriptionFailure", "transcriptionFailureDetails"]

    /// Makes `text` the transcript; the one it replaces moves to `previousRuns`.
    static func store(_ text: String, duration: Double, in transcription: inout [String: Any]) throws {
        let transcript = normalizeTranscript(text)
        try archivePreviousRun(in: &transcription, replacingWith: transcript)
        transcription["transcript"] = transcript
        if transcript.isEmpty {
            transcription.removeValue(forKey: "speechStatus")
        } else {
            transcription["speechStatus"] = TranscriptionSpeechStatus.speech.rawValue
        }
        if duration.isFinite, duration > 0 {
            transcription["audioDurationSec"] = duration
        }
    }

    public func recordTranscriptionFailure(for file: URL, reason: CoreTranscriptionFailureReason, underlying: Error?) -> String {
        let label = failureReasonLabel(reason, underlying: underlying)
        persistTranscriptionFailure(file: file, reason: reason, underlying: underlying)
        return label
    }

    // MARK: - Private Helpers

    private func metadata(for file: URL) -> [String: Any] {
        let metaURL = FileStore.metadataURL(forRecordingURL: file)
        guard let data = try? Data(contentsOf: metaURL) else { return [:] }
        sidecarReadCount += 1
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private static func normalizeTranscript(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        s = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        s = s.replacingOccurrences(of: " ,", with: ",")
        s = s.replacingOccurrences(of: " .", with: ".")
        return s
    }
}
