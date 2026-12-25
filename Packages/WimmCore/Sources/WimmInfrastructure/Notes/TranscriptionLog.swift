import Foundation
import WimmDomain

/// What became of a run's text.
public enum RunOutcome: Sendable {
    case stored
    /// Silence does not replace a text that is there.
    case kept
    /// The model gave no text and did not call it silence: there was nothing to store.
    case empty
}

/// Stores what a model made of a file. Throws when it could not: the text is then nowhere on disk.
/// A recording is decoded first, since its sound tells whether the text can be all that was said.
@discardableResult
public func recordRunSuccess(
    file: URL,
    provider: String,
    model: String,
    audioDuration: Double?,
    startedAt: Date,
    elapsedSeconds: Double,
    transcript: String,
    speechStatus: TranscriptionSpeechStatus,
    rawResponse: String?,
    agentRecommendation: String? = nil,
    agentReason: String? = nil,
    confidence: Float? = nil,
    timedWords: [SpeakerTurns.Word] = []
) throws -> RunOutcome {
    var run: [String: Any] = [
        "provider": provider, "model": model, "text": transcript, "is_silence": speechStatus == .noSpeech,
        "started_at": ISO8601.string(from: startedAt), "elapsed_ms": Int(elapsedSeconds * 1000),
    ]
    run["raw"] = rawResponse
    run["agent_recommendation"] = agentRecommendation
    run["agent_reason"] = agentReason
    // JSON has no other numbers, and one of them would lose the whole text.
    if let audioDuration, audioDuration.isFinite { run["audio_seconds"] = audioDuration }
    if let confidence, confidence.isFinite { run["confidence"] = confidence }
    run["words"] = timedWords.filter { $0.start.isFinite && $0.end.isFinite }.map { word in
        var timed: [String: Any] = ["start": word.start, "end": word.end]
        if let confidence = word.confidence, confidence.isFinite { timed["confidence"] = confidence }
        return timed
    }
    if speechStatus == .speech, FileStore.isAudioFile(file), let sound = TranscriptHealth.profile(of: file),
       sound.secondRMS.allSatisfy(\.isFinite) {
        run["sound"] = [
            "seconds": sound.duration, "loudness": sound.secondRMS,
            "speech": sound.speechIntervals.map { [$0.start, $0.end] },
        ]
    }
    switch try NoteChange.make("run", run, of: file).kept {
    case nil: return .stored
    case "text": return .kept
    default: return .empty
    }
}

/// Under `transcription`, `ocr` and `document`: the texts that later runs replaced, newest last.
let transcriptionPreviousRunsKey = "previousRuns"
