import Foundation
import WimmDomain

/// Stores what was read off a note's pictures. Of the note itself only a picture's own text
/// changes, never the words of a recording.
public enum ImageBatchStore {
    /// Returns how many of the records were stored.
    public static func apply(_ records: [(LibraryImageInventory.Target, ImageBatchRecord)], to note: URL) throws -> Int {
        var images: [[String: Any]] = []
        for (target, record) in records where record.isComplete && target.kind != .orphan {
            var image: [String: Any] = [
                "record": try record.sidecarValue(), "text": record.text, "provider": record.provider, "model": record.model,
                "elapsed_ms": Int(record.seconds * 1000),
            ]
            image["completed_at"] = record.completedAt
            if target.kind == .screenshot {
                image["screenshot"] = target.image
            } else if !LibraryImageInventory.isImage(note) {
                throw NSError(domain: "ImageBatchStore", code: 1, userInfo: [NSLocalizedDescriptionKey:"Refusing to replace a non-image or parent transcript"])
            }
            images.append(image)
        }
        guard !images.isEmpty else { return 0 }
        try NoteChange.make("images", ["images": images], of: note)
        return images.count
    }
}
