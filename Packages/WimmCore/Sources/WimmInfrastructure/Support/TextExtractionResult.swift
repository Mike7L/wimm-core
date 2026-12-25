import Foundation

/// Unified text extraction result structure used across OCR and document processing
public struct TextExtractionResult {
    public let text: String
    public let provider: String
    public let model: String?
    public let pageCount: Int?
    
    public init(text: String, provider: String, model: String? = nil, pageCount: Int? = nil) {
        self.text = text
        self.provider = provider
        self.model = model
        self.pageCount = pageCount
    }
}

/// Standard provider names for text extraction
public enum TextExtractionProvider {
    public static let vision = "vision"
    public static let pdfKit = "pdfkit"
    public static let gemini = "gemini"
    public static let plainText = "plain-text"
}
