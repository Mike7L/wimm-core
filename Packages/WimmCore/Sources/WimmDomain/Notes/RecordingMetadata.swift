import Foundation

/// What the iPhone's recorder keeps of a recording in progress (`NoteChange` "recorder" writes it),
/// so that one that was cut off is found again.
public struct RecordingMetadata: Decodable {
    /// Durable identity allocated before capture starts.
    public let recordingID: UUID?

    /// Path to the audio file
    public let recordingURL: URL
    
    /// The note's text: of a file run, else as it was heard while recording
    public let transcription: String

    /// The live text of an old build, which wrote it as a plain string; else empty
    let plainText: String
    
    /// Duration in seconds at the time of save
    public let duration: TimeInterval
    
    /// Timestamp when recording was created
    public let timestamp: Date
    
    /// Whether recording has been completed
    public let isComplete: Bool
    
    /// Timestamp of last metadata save
    public let lastSaved: Date
    
    // MARK: - Decoding
    
    enum CodingKeys: String, CodingKey {
        case recordingURL, recordingID = "recordingId", transcription, duration, timestamp, isComplete, lastSaved
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Handle URL decoding - support both absolute and relative paths
        let urlString = try container.decode(String.self, forKey: .recordingURL)
        if let url = URL(string: urlString), url.scheme != nil {
            recordingURL = url
        } else {
            // Fallback: treat as relative path
            recordingURL = FileStore.resolveRelativePath(urlString)
        }
        recordingID = try container.decodeIfPresent(UUID.self, forKey: .recordingID)
        
        if let text = try? container.decode(String.self, forKey: .transcription) {
            transcription = text
            plainText = text
        } else {
            let run = try? container.decode(TranscriptionObject.self, forKey: .transcription)
            transcription = run?.transcript ?? run?.localTranscript ?? ""
            plainText = ""
        }
        duration = try container.decode(TimeInterval.self, forKey: .duration)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        isComplete = try container.decode(Bool.self, forKey: .isComplete)
        lastSaved = try container.decode(Date.self, forKey: .lastSaved)
    }
    
    private struct TranscriptionObject: Decodable {
        let transcript: String?
        let localTranscript: String?
    }
}

// MARK: - Metadata File Helpers

extension RecordingMetadata {
    /// Returns the URL where metadata should be saved for a given recording
    public static func metadataURL(for recordingURL: URL) -> URL {
        recordingURL
            .deletingPathExtension()
            .appendingPathExtension("meta.json")
    }
    
    /// An old note may have only a `.metadata.json`.
    public static func load(for recordingURL: URL) throws -> RecordingMetadata {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RecordingMetadata.self, from: Data(contentsOf: FileStore.metadataURL(forRecordingURL: recordingURL)))
    }
}
