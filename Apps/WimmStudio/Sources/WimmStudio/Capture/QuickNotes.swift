import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WimmDomain
import WimmInfrastructure

/// One-click notes from the HUD: a screenshot of the screen under the
/// pointer, or whatever is on the clipboard. Each becomes an ordinary library
/// note (`RecordingIdentity` sidecar + file in the recordings directory),
/// independent of a running recording.
@MainActor
enum QuickNotes {
    enum Failure: LocalizedError {
        case screenshotFailed
        case emptyClipboard

        var errorDescription: String? {
            switch self {
            case .screenshotFailed: "Screenshot failed (Screen Recording permission?)"
            case .emptyClipboard: "Clipboard has nothing to save"
            }
        }
    }

    /// Captures the display under the pointer with `screencapture`, hiding
    /// the HUD for the shot.
    static func screenshot() async throws -> URL {
        let url = try newNoteURL(extension: "heic")
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("wimm-screenshot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let display = (NSScreen.screens.firstIndex { $0.frame.contains(NSEvent.mouseLocation) } ?? 0) + 1
        let hud = NSApp.windows.compactMap { $0 as? ResponsiveHUDPanel }.filter(\.isVisible).map { ($0, $0.alphaValue) }
        hud.forEach { $0.0.alphaValue = 0 }
        defer { hud.forEach { $0.0.alphaValue = $0.1 } }
        // Let the window server drop the HUD from the frame before the shot.
        try? await Task.sleep(for: .milliseconds(120))
        let status = await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-t", "png", "-D\(display)", temporary.path]
            do { try process.run() } catch { return Int32(-1) }
            process.waitUntilExit()
            return process.terminationStatus
        }.value
        // Decoding and HEIC encoding a full-display shot is heavy: off the main actor.
        let saved = await Task.detached(priority: .userInitiated) {
            status == 0 && QuickNotes.saveScreenshot(from: temporary, to: url)
        }.value
        guard saved else {
            // Drop the sidecar `newNoteURL` just wrote, or it lingers as an orphan.
            try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: url))
            try? FileManager.default.removeItem(at: url)
            throw Failure.screenshotFailed
        }
        FileStore.upsertMetadata(for: url, updates: ["title": "Screenshot", "origin": ["source": "studio-screenshot"]])
        DeviceLocation.stampCurrent(for: url)
        return url
    }

    /// Match Wimm's screenshot storage: HEIC at 0.8, preserving pixel dimensions.
    /// The decoded pixels are not cached by ImageIO and go with the pool, not
    /// at some later turn of a run loop.
    nonisolated static func saveScreenshot(from source: URL, to destination: URL) -> Bool {
        autoreleasepool { () -> Bool in
            let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let input = CGImageSourceCreateWithURL(source as CFURL, noCache),
                  let image = CGImageSourceCreateImageAtIndex(input, 0, noCache),
                  let output = CGImageDestinationCreateWithURL(
                    destination as CFURL, UTType.heic.identifier as CFString, 1, nil
                  ) else { return false }
            CGImageDestinationAddImage(output, image, [
                kCGImageDestinationLossyCompressionQuality: 0.8,
            ] as CFDictionary)
            return CGImageDestinationFinalize(output)
        }
    }

    /// Saves the clipboard as notes: copied files of a supported type, else an
    /// image, else text.
    static func pasteClipboard() throws -> [URL] {
        let board = NSPasteboard.general
        let urls: [URL]
        let files = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter { FileStore.isSupportedRecordingFile($0) }
        if !files.isEmpty {
            urls = try files.map { source in
                // A copied photo is dated by when it was shot; `addedAt` keeps today.
                let url = try newNoteURL(extension: source.pathExtension.lowercased(),
                                         createdAt: MediaOrigin.shotAt(imageAt: source))
                try FileManager.default.copyItem(at: source, to: url)
                FileStore.upsertMetadata(for: url, updates: [
                    "title": source.deletingPathExtension().lastPathComponent,
                    "origin": ["source": "studio-clipboard", "file": source.lastPathComponent],
                    NoteAddedDate.metadataKey: ISO8601.string(from: Date()),
                ])
                // A copied file carries its own place (photo EXIF) or none.
                MediaLocation.stampFromFile(for: url)
                return url
            }
        } else if let png = clipboardImagePNG(board) {
            let url = try newNoteURL(extension: "png")
            try png.write(to: url, options: .atomic)
            FileStore.upsertMetadata(for: url, updates: ["title": "Pasted image", "origin": ["source": "studio-clipboard"]])
            DeviceLocation.stampCurrent(for: url)
            urls = [url]
        } else {
            let text = (board.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw Failure.emptyClipboard }
            let url = try newNoteURL(extension: "txt")
            try Data(text.utf8).write(to: url, options: .atomic)
            let firstLine = String(text.split(whereSeparator: \.isNewline).first ?? Substring(text)).prefix(80)
            FileStore.upsertMetadata(for: url, updates: ["title": String(firstLine), "origin": ["source": "studio-clipboard"]])
            DeviceLocation.stampCurrent(for: url)
            urls = [url]
        }
        return urls
    }

    /// The clipboard picture as PNG, as before: NSImage → TIFF → bitmap → PNG.
    /// The image and its TIFF copy (both full size) are released before the
    /// note is written instead of when the main run loop drains its pool.
    private static func clipboardImagePNG(_ board: NSPasteboard) -> Data? {
        autoreleasepool { () -> Data? in
            guard let image = NSImage(pasteboard: board), let tiff = image.tiffRepresentation else { return nil }
            return NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        }
    }

    /// A typed text note.
    static func saveText(_ text: String, title: String, source: String) throws -> URL {
        let url = try newNoteURL(extension: "txt")
        try Data(text.utf8).write(to: url, options: .atomic)
        FileStore.upsertMetadata(for: url, updates: ["title": title, "origin": ["source": source]])
        DeviceLocation.stampCurrent(for: url)
        return url
    }

    private static func newNoteURL(extension ext: String, createdAt: Date? = nil) throws -> URL {
        try FileStore.ensureDirectoryExists()
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
        let identity = RecordingIdentity(createdAt: createdAt ?? Date())
        let url = FileStore.newRecordingURL(identity: identity, extension: ext)
        identity.persist(for: url)
        return url
    }
}
