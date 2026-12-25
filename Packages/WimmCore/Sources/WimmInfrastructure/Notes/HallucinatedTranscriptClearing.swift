import Foundation
import WimmDomain

/// Turns a note whose stored transcript was made up over silence into the
/// shape the app gives a genuine no-speech recording: empty transcript,
/// `speechStatus = no_speech`, and no model-written card text.
///
/// Used only after a fresh transcription answered `[[NO_SPEECH]]` for a note
/// `audit-transcripts` flagged — `recordRunSuccess` deliberately never lets an
/// empty result replace earlier text, so the made-up text survives a retry.
public enum HallucinatedTranscriptClearing {
    public enum Outcome: Equatable, Sendable {
        /// With the text that goes.
        case cleared(text: String)
        /// The user edited the card text by hand — never overwrite that.
        case skippedUserEdited
        case skippedAlreadyEmpty
    }

    /// Without `apply` only says what would become of the note.
    public static func clear(_ file: URL, reason: String, apply: Bool) throws -> Outcome {
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: file))
        let sidecar = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard let text = TranscriptRuns.nonEmpty((sidecar["transcription"] as? [String: Any])?["transcript"]) else {
            return .skippedAlreadyEmpty
        }
        // A JSON `null` here means "never edited" (older cards write it).
        if let edited = (sidecar["noteCard"] as? [String: Any])?["refined_edited_at"], !(edited is NSNull) {
            return .skippedUserEdited
        }
        guard apply else { return .cleared(text: text) }
        switch try NoteChange.make("clear", ["reason": reason], of: file).kept {
        case nil: return .cleared(text: text)
        case "edited": return .skippedUserEdited
        default: return .skippedAlreadyEmpty
        }
    }
}
