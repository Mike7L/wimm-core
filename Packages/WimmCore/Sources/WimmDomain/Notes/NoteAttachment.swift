import Foundation

// MARK: - Schemas

public enum Schemas {
    public static let noteCard = "NoteCard@v1"
}

// MARK: - AttachmentType

public enum AttachmentType: String, Codable, CaseIterable, Sendable {
    case image = "image"
    case audio = "audio"
    case video = "video"
    case document = "document"
    case pdf = "pdf"
    case other = "other"

    public init(fromExtension ext: String) {
        let normalized = ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if ["image", "png", "jpg", "jpeg", "heic", "gif", "bmp", "tiff"].contains(normalized) {
            self = .image
        } else if ["audio", "wav", "mp3", "m4a", "aac", "aiff", "aif", "caf", "flac"].contains(
            normalized)
        {
            self = .audio
        } else if ["opus", "oga", "ogg"].contains(normalized) {
            self = .audio
        } else if ["video", "mp4", "mov", "avi", "mkv"].contains(normalized) {
            self = .video
        } else if normalized == "pdf" {
            self = .pdf
        } else if ["doc", "docx", "txt", "md", "markdown", "rtf", "pages"].contains(normalized) {
            self = .document
        } else {
            self = .other
        }
    }
}
