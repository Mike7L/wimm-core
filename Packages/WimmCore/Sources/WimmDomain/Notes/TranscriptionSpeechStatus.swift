/// Semantic outcome of a successful transcription run.
///
/// Absence means legacy/unknown metadata. `noSpeech` is deliberately distinct
/// from an empty provider response, which is a transcription failure.
public enum TranscriptionSpeechStatus: String, Codable, Sendable {
    case speech
    case noSpeech = "no_speech"
}
