import Foundation
import WimmDomain

/// The three ways a note's audio gets written down, each kept in its own place
/// in the sidecar's `transcription` dictionary so none overwrites another:
///
/// - `realtime` — the live text captured while recording
///   (`transcription.localTranscript`; on old iPhone notes the whole
///   `transcription` value is that plain string);
/// - `local` — the latest on-device file run (Parakeet, WhisperKit, native);
/// - `cloud` — the latest cloud file run (Gemini; older notes also have OpenRouter).
///
/// The file runs are not separate slots: the current run lives in
/// `transcription.transcript` (+ `provider`/`model`), the runs it replaced in
/// `transcription.previousRuns`. The latest local and cloud run are derived
/// from those two by provider, and the archive never evicts the newest run of
/// a kind (`runs.rs`), so both stay addressable however often the
/// note is re-run with the other one.
public enum TranscriptKind: String, Sendable, CaseIterable {
    case realtime
    case local
    case cloud

    /// The kind a hear-model identifier transcribes with: cloud unless it names an on-device model.
    public static func ofModel(_ model: String) -> TranscriptKind {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ParakeetModel.isParakeet(lower) || lower.hasPrefix("whisper:") || lower.hasPrefix("whisper/")
            || lower.hasPrefix("local/") || lower == "native" || lower.hasPrefix("apple")
            || lower == "vnrecognizetext" || lower == "vision" || lower == "pdfkit" {
            return .local
        }
        return .cloud
    }

    /// The hear model a "Transcribe again" of this kind runs, without touching
    /// the hear model in Settings: Parakeet for on-device; for cloud the
    /// configured hear model when it is a cloud one, else the default Gemini.
    /// nil for `realtime` — that text only exists while recording.
    public func retranscriptionModel(configured: String = Config.transcribeModel) -> String? {
        switch self {
        case .realtime: return nil
        case .local: return ParakeetModel.ultra
        case .cloud:
            return Self.ofModel(configured) == .cloud ? configured : ModelSelection.defaultGeminiModel
        }
    }
}

public enum TranscriptRuns {
    /// The words of the present file run. Live text that was promoted into `transcript` is not one.
    public static func current(in transcription: [String: Any]) -> String? {
        guard let text = nonEmpty(transcription["transcript"]),
              transcription["provider"] != nil || text != nonEmpty(transcription["localTranscript"]) else { return nil }
        return text
    }

    static func nonEmpty(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }
}
