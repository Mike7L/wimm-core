import Foundation
import WimmDomain

/// Writes a note's own OCR result. One note = one media: every image or
/// document is its own note, so the text goes into its own sidecar (`ocr`, and
/// `document` for a non-audio note), never into another note's `attachments`.
/// Throws when the text was not saved.
public enum NoteOCRStore {
    /// OCR of a standalone document also becomes the transcript run the Reader
    /// uses as its body. A recording's screenshot keeps the recording's body.
    public static func saveDocumentOCR(for file: URL, text: String, provider: String, model: String,
                                       startedAt: Date) throws {
        try save(file, text, provider, model, startedAt, isBody: true)
    }

    public static func saveOCR(for file: URL, text: String, provider: String, model: String,
                               startedAt: Date) throws {
        try save(file, text, provider, model, startedAt, isBody: false)
    }

    private static func save(_ file: URL, _ text: String, _ provider: String, _ model: String,
                             _ startedAt: Date, isBody: Bool) throws {
        try NoteChange.make("picture", [
            "text": text, "provider": provider, "model": model, "started_at": ISO8601.string(from: startedAt),
            "elapsed_ms": Int(Date().timeIntervalSince(startedAt) * 1000), "is_body": isBody,
        ], of: file)
    }
}
