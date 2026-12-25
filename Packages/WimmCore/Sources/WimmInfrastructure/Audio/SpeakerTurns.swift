import Foundation

/// Who said what: Parakeet's word timings and an offline diarizer's speaker spans, which the
/// core matches (`speaker_turns`).
public enum SpeakerTurns {
    public struct Word: Sendable, Equatable {
        public let text: String
        public let start: Double
        public let end: Double
        public let confidence: Float?

        public init(text: String, start: Double, end: Double, confidence: Float? = nil) {
            self.text = text
            self.start = start
            self.end = end
            self.confidence = confidence
        }
    }

    public struct Span: Sendable, Equatable {
        public let speaker: String
        public let start: Double
        public let end: Double

        public init(speaker: String, start: Double, end: Double) {
            self.speaker = speaker
            self.start = start
            self.end = end
        }
    }

    /// One uninterrupted stretch of one speaker. `speaker` is 1-based, numbered by first appearance.
    public struct Turn: Sendable, Equatable, Decodable {
        public let speaker: Int
        public let start: Double
        public let end: Double
        public let text: String

        public init(speaker: Int, start: Double, end: Double, text: String) {
            self.speaker = speaker
            self.start = start
            self.end = end
            self.text = text
        }
    }

    /// "Голос 1: …" paragraphs, one per turn — readable, copyable, and usable as the note body.
    public static func render(_ turns: [Turn], label: (Int) -> String) -> String {
        turns.map { "\(label($0.speaker)): \($0.text)" }.joined(separator: "\n\n")
    }
}
