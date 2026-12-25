import Foundation

/// What a note is, by its extension: the same table as `NoteKind` in the core, for files that are not read there.
public enum NoteContent {
    public enum Kind: String, Decodable, Sendable {
        case audio, text, pdf, image, document
    }

    private static let typedTextExtensions: Set<String> = ["txt", "md", "markdown"]
    private static let imageExtensions: Set<String> = ["heic", "heif", "png", "jpg", "jpeg", "gif", "tiff", "tif", "webp", "bmp"]

    public static func kind(of url: URL) -> Kind {
        if FileStore.isAudioFile(url) { return .audio }
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return .pdf }
        if imageExtensions.contains(ext) { return .image }
        if typedTextExtensions.contains(ext) { return .text }
        return .document
    }
}
