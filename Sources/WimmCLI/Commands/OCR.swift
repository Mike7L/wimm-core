import ArgumentParser
import Foundation
import ImageIO
import WimmDomain
import WimmInfrastructure

struct OCR: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Extract text and scene descriptions from images and PDF files using OCR"
    )

    @Argument(help: "Path to the file to process (PDF, HEIC, PNG, JPG, etc.)")
    var path: String?

    @Option(name: .long, help: "Process the most recent N notes with photos in the library")
    var recent: Int?

    @Flag(name: .long, help: "Persist the OCR results into note sidecars (archiving previous runs in previousRuns)")
    var apply: Bool = false

    @Option(name: .long, help: "Limit number of OCR pages for PDF files")
    var maxPages: Int = 50

    @Flag(name: .long, help: "Output in JSON format")
    var json: Bool = false

    mutating func run() async throws {
        if let recent {
            guard recent >= 1 else {
                throw ValidationError("--recent must be at least 1")
            }
            _ = try RustCoreLibrary.open()
            try await runRecentPhotoNotes(limit: recent)
            return
        }

        guard let path else {
            throw ValidationError("Provide a file <path> or --recent <N>")
        }

        let filePath = (path as NSString).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: filePath).standardizedFileURL

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ValidationError("File not found: \(fileURL.path)")
        }

        let ext = fileURL.pathExtension.lowercased()
        let supportedExtensions = Set(["pdf", "heic", "png", "jpg", "jpeg", "tif", "tiff", "bmp", "webp", "gif"])
        guard supportedExtensions.contains(ext) else {
            throw ValidationError(
                "Unsupported file type: \(ext). Supported: pdf, heic, png, jpg, jpeg, tif, tiff, bmp, webp, gif"
            )
        }

        if apply { try RustCoreLibrary.openToWrite([fileURL]) }
        let importer = DocumentImporter()
        let startedAt = Date()

        do {
            guard
                let extraction = try await importer.extractDocumentText(
                    for: fileURL,
                    allowOCR: true,
                    maxPDFOCRPages: max(1, maxPages)
                )
            else {
                if json {
                    let result = OCRResult(
                        file: fileURL.lastPathComponent, text: "", provider: nil, model: nil,
                        pageCount: nil, error: "No text extracted")
                    try printJSON(result)
                } else {
                    print("No text could be extracted from \(fileURL.lastPathComponent)")
                }
                return
            }

            let text = extraction.text.trimmingCharacters(in: .whitespacesAndNewlines)

            if apply, !text.isEmpty {
                try NoteOCRStore.saveDocumentOCR(
                    for: fileURL,
                    text: text,
                    provider: extraction.provider,
                    model: extraction.model ?? "VNRecognizeText",
                    startedAt: startedAt
                )
            }

            if json {
                let result = OCRResult(
                    file: fileURL.lastPathComponent,
                    text: text,
                    provider: extraction.provider,
                    model: extraction.model,
                    pageCount: extraction.pageCount,
                    error: nil
                )
                try printJSON(result)
            } else {
                print("File: \(fileURL.lastPathComponent)")
                print("Provider: \(extraction.provider)")
                if let model = extraction.model {
                    print("Model: \(model)")
                }
                if let pageCount = extraction.pageCount {
                    print("Pages: \(pageCount)")
                }
                print("Text length: \(text.count) chars")
                print("---")
                print(text)
            }
        } catch {
            if json {
                let result = OCRResult(
                    file: fileURL.lastPathComponent, text: "", provider: nil, model: nil,
                    pageCount: nil, error: error.localizedDescription)
                try printJSON(result)
            } else {
                print("OCR failed: \(error.localizedDescription)")
            }
            throw ExitCode(1)
        }
    }

    // MARK: - Batch Recent Photo Notes

    /// A picture that is a note of its own, or the screenshot beside a recording.
    private struct PhotoNote {
        let note: URL
        let image: URL
    }

    /// Newest first. The library is read whole: the report says how many there are.
    private static func photoNotes() async throws -> [PhotoNote] {
        let view = try LibraryView()
        var rows: [String: LibraryRow] = [:]
        var ask = LibraryView.Ask.all, left = 0
        repeat {
            let answer = try await view.look(ask)
            for row in answer.rows { rows[row.file] = row }
            for file in answer.gone { rows[file] = nil }
            (ask, left) = (.step, answer.left)
        } while left > 0
        let folder = FileStore.recordingsDirectory()
        return rows.values.sorted { ($0.date, $0.file) > ($1.date, $1.file) }.compactMap { row in
            let note = folder.appendingPathComponent(row.file)
            switch row.kind {
            case .image: return PhotoNote(note: note, image: note)
            case .audio:
                let screenshot = FileStore.screenshotURL(forRecordingURL: note)
                return FileManager.default.fileExists(atPath: screenshot.path) ? PhotoNote(note: note, image: screenshot) : nil
            case .text, .pdf, .document: return nil
            }
        }
    }

    private func runRecentPhotoNotes(limit: Int) async throws {
        let found = try await Self.photoNotes()
        let selected = found.prefix(limit)
        print("Recent photo notes OCR\(apply ? " [apply]" : " [dry-run]")")
        print("Matched notes: \(selected.count) (requested: \(limit), total in library: \(found.count))")
        print("Total photos across selected notes: \(selected.count)")

        let importer = DocumentImporter(ocrEngine: .vision)
        var succeeded = 0
        var empty = 0
        var failed = 0
        var sceneCount = 0
        var docCount = 0

        for (index, photo) in selected.enumerated() {
            let startedAt = Date()
            let name = "[\(index + 1)/\(selected.count)] \(photo.note.lastPathComponent) -> \(photo.image.lastPathComponent)"
            do {
                if try Self.isTooSmallToRead(photo.image) {
                    empty += 1
                    continue
                }
                let text = try await importer.extractTextFromImage(at: photo.image)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if apply {
                    let save = photo.image == photo.note ? NoteOCRStore.saveDocumentOCR : NoteOCRStore.saveOCR
                    try save(photo.note, text, TextExtractionProvider.vision, "VNRecognizeText", startedAt)
                }

                // Counted once saved: a save that fails is one of the failures below.
                if text.isEmpty {
                    empty += 1
                } else {
                    succeeded += 1
                    if text.hasPrefix("[scene:") {
                        sceneCount += 1
                    } else {
                        docCount += 1
                    }
                }

                let preview = text.replacingOccurrences(of: "\n", with: " ⏎ ")
                let snippet = preview.count > 120 ? String(preview.prefix(120)) + "…" : preview
                print("\(name) (\(text.count) chars): \(snippet.isEmpty ? "(empty)" : snippet)")
            } catch {
                failed += 1
                print("\(name): FAILED \(error.localizedDescription)")
            }
        }

        print("---")
        print("Done: \(succeeded) with output (documents: \(docCount), scene/mixed: \(sceneCount)), \(empty) empty, \(failed) failed.")
        if failed > 0 { throw ExitCode.failure }
    }

    private static func isTooSmallToRead(_ url: URL) throws -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int
        else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path]) }
        return min(width, height) < 8
    }
}

private struct OCRResult: Encodable {
    let file: String
    let text: String
    let provider: String?
    let model: String?
    let pageCount: Int?
    let error: String?
}

private func printJSON<T: Encodable>(_ payload: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(payload)
    if let output = String(data: data, encoding: .utf8) {
        print(output)
    }
}
