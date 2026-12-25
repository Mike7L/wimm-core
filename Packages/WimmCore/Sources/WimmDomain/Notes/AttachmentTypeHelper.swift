import Foundation

/// The types of files, besides recordings, that become notes.
public enum AttachmentTypeHelper {
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "gif", "webp"]
    public static let textExtensions: Set<String> = ["txt", "md", "markdown", "log", "csv", "text"]
    public static let pdfExtensions: Set<String> = ["pdf"]
    public static let officeExtensions: Set<String> = ["docx", "doc"]
}
