import CoreGraphics
import Foundation
import WimmDomain
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public typealias DocumentExtraction = TextExtractionResult

public struct DocumentImporter: @unchecked Sendable {
    private let fileManager = FileManager.default
    private let ocrEngine: DocumentOCREngine
    private let provider: OCRProvider
    private let transport: LLMTransport

    public static let imageExtensions: Set<String> = AttachmentTypeHelper.imageExtensions
    public static let textExtensions: Set<String> = AttachmentTypeHelper.textExtensions
    public static let officeExtensions: Set<String> = AttachmentTypeHelper.officeExtensions

    public init(
        ocrEngine: DocumentOCREngine = DocumentOCRConfig.engine,
        ocrProvider: OCRProvider? = nil,
        transport: LLMTransport = .shared
    ) {
        self.ocrEngine = ocrEngine
        self.transport = transport

        if let ocrProvider {
            self.provider = ocrProvider
        } else {
            switch ocrEngine {
            case .mlx:
                self.provider = LocalPhotoOCRProvider()
            case .vision:
                self.provider = VisionOCRProvider()
            case .gemini:
                self.provider = GeminiOCRProvider(
                    model: DocumentOCRConfig.geminiModel, transport: transport)
            }
        }
    }

    public func extractTextFromImage(at url: URL) async throws -> String {
        if ocrEngine == .mlx { return try await provider.performOCR(on: LocalPhotoInput.load(url)) }
        #if canImport(AppKit)
        guard let image = NSImage(contentsOf: url),
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return "" }
        #elseif canImport(UIKit)
        // `UIImage.cgImage` is the unrotated sensor bitmap; decode with the
        // EXIF orientation applied so OCR reads the photo upright.
        guard let cgImage = try? LocalPhotoInput.load(url) else { return "" }
        #else
        return ""
        #endif

        return try await provider.performOCR(on: cgImage)
    }

    public func extractText(
        from pdfURL: URL, allowOCR: Bool = true, maxOCRPages: Int? = nil
    ) async throws -> DocumentExtraction {
        let sourceHash = try ImageBatchRecord.hash(pdfURL)
        guard let doc = PDFDocument(url: pdfURL) else {
            throw NSError(
                domain: "WimmDocumentImport", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to open PDF"])
        }
        generatePreviewIfNeeded(for: doc, fileURL: pdfURL)
        let pageCount = doc.pageCount
        var pages: [String] = []
        var usedOCR = false
        let limit = maxOCRPages.map { min(max(1, $0), pageCount) } ?? pageCount
        for index in 0..<pageCount {
            guard let page = doc.page(at: index) else { continue }
            var text = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty, allowOCR, index < limit, let image = makePageCGImage(page) {
                usedOCR = true
                do {
                    text = provider is VisionOCRProvider || provider is LocalPhotoOCRProvider
                        ? try await ImageUnderstanding.extractRaster(image, source: pdfURL, sourceSHA256: sourceHash, engine: ocrEngine).text
                        : try await provider.performOCR(on: image)
                } catch is CancellationError { throw CancellationError() }
                // One unreadable page does not cost the note the others.
                catch { log("OCR failed for page \(index + 1): \(type(of: error))") }
            }
            if !text.isEmpty { pages.append("[page \(index + 1)]\n" + text) }
        }
        guard try ImageBatchRecord.hash(pdfURL) == sourceHash else { throw CocoaError(.fileReadUnknown) }
        let combinedText = pages.joined(separator: "\n\n")
        if !usedOCR {
            return TextExtractionResult(
                text: combinedText, provider: TextExtractionProvider.pdfKit, model: "PDFKit", pageCount: pageCount)
        }
        let modelName: String
        let providerName: String
        switch ocrEngine {
        case .mlx:
            providerName = LocalPhotoModel.provider
            modelName = LocalPhotoModel.identifier + " + Apple Vision"
        case .vision:
            providerName = TextExtractionProvider.vision
            modelName = "VNRecognizeText"
        case .gemini:
            providerName = TextExtractionProvider.gemini
            modelName = DocumentOCRConfig.geminiModel
        }

        return TextExtractionResult(
            text: combinedText, provider: providerName, model: modelName, pageCount: pageCount)
    }

    public func extractDocumentText(
        for fileURL: URL,
        allowOCR: Bool = true,
        maxPDFOCRPages: Int? = nil
    ) async throws -> DocumentExtraction? {
        let ext = fileURL.pathExtension.lowercased()
        let extraction: DocumentExtraction

        if ext == "txt" {
            guard let text = readTextFile(from: fileURL) else { return nil }
            extraction = TextExtractionResult(
                text: text,
                provider: TextExtractionProvider.plainText,
                model: nil,
                pageCount: nil
            )
        } else if ext == "pdf" {
            extraction = try await extractText(
                from: fileURL,
                allowOCR: allowOCR,
                maxOCRPages: maxPDFOCRPages
            )
        } else if Self.imageExtensions.contains(ext) {
            guard allowOCR else { return nil }
            if provider is VisionOCRProvider || provider is LocalPhotoOCRProvider {
                let record = try await ImageUnderstanding.extract(fileURL,engine:ocrEngine)
                return TextExtractionResult(text:record.text,provider:record.provider,model:record.model)
            }
            let text = try await extractTextFromImage(at: fileURL)
            let providerName: String
            let modelName: String
            switch ocrEngine {
            case .mlx:
                providerName = LocalPhotoModel.provider
                modelName = LocalPhotoModel.identifier + " + Apple Vision"
            case .vision:
                providerName = TextExtractionProvider.vision
                modelName = "VNRecognizeText"
            case .gemini:
                providerName = TextExtractionProvider.gemini
                modelName = DocumentOCRConfig.geminiModel
            }
            extraction = TextExtractionResult(
                text: text,
                provider: providerName,
                model: modelName,
                pageCount: nil
            )
        } else if Self.officeExtensions.contains(ext) {
            let text = try await extractTextFromOffice(at: fileURL)
            extraction = TextExtractionResult(
                text: text,
                provider: "native",
                model: "NSAttributedString",
                pageCount: nil
            )
        } else if Self.textExtensions.contains(ext) {
            guard let text = readTextFile(from: fileURL) else { return nil }
            extraction = TextExtractionResult(
                text: text,
                provider: TextExtractionProvider.plainText,
                model: nil,
                pageCount: nil
            )
        } else {
            return nil
        }

        return extraction
    }

    private func extractTextFromOffice(at url: URL) async throws -> String {
        #if canImport(AppKit)
        try await Task.detached {
            let ext = url.pathExtension.lowercased()
            var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [:]

            if ext == "doc" {
                options[.documentType] = NSAttributedString.DocumentType.docFormat
            } else {
                options[.documentType] = NSAttributedString.DocumentType.officeOpenXML
            }

            let str = try NSAttributedString(url: url, options: options, documentAttributes: nil)
            return str.string
        }.value
        #else
        throw NSError(
            domain: "WimmDocumentImport",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Office text extraction is not supported on this platform"]
        )
        #endif
    }

    private func makePageCGImage(_ page: PDFPage, scale: CGFloat = 2) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let size = CGSize(
            width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        let image = page.thumbnail(of: size, for: .mediaBox)
        #if canImport(AppKit)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #elseif canImport(UIKit)
        return image.cgImage
        #else
        return nil
        #endif
    }

    private func generatePreviewIfNeeded(for doc: PDFDocument, fileURL: URL) {
        let previewURL = FileStore.screenshotURL(forRecordingURL: fileURL)
        guard !fileManager.fileExists(atPath: previewURL.path) else { return }
        guard let page = doc.page(at: 0),
            let cgImage = makePageCGImage(page, scale: 1.5)
        else { return }

        let destUTI = UTType.heic.identifier as CFString
        guard let dest = CGImageDestinationCreateWithURL(previewURL as CFURL, destUTI, 1, nil)
        else { return }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        _ = CGImageDestinationFinalize(dest)
    }

    private func readTextFile(from url: URL) -> String? {
        if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        if let text = try? String(contentsOf: url, encoding: .utf16) { return text }
        if let text = try? String(contentsOf: url, encoding: .isoLatin1) { return text }
        return nil
    }
}
