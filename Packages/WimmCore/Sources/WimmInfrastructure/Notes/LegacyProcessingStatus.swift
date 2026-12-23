import Foundation

/// Legacy string-based processing status stored in `.meta.json`
/// (`processingStatus` key).
public enum LegacyProcessingStatus: String, Codable, Sendable {
    case pending = "pending"
    case processing = "processing"
    case completed = "completed"
    case failed = "failed"
    case orphan = "orphan"
}
