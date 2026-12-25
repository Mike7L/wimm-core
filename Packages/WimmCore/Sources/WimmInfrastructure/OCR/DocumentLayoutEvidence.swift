import Foundation
import CoreGraphics
import WimmDomain

/// Rebuildable detector output, not a verified semantic document model.
public struct DocumentLayoutEvidence: Codable, Sendable {
    public struct Box: Codable, Sendable, Equatable {
        public let x: Double, y: Double, width: Double, height: Double
        public init(_ rect: CGRect) {
            x = Double(rect.minX); y = Double(rect.minY)
            width = Double(rect.width); height = Double(rect.height)
        }
    }
    public struct Line: Codable, Sendable {
        public let id: String, text: String
        public let box: Box
        public let confidence: Float?
        public let alternatives: [String]
    }
    public struct Block: Codable, Sendable {
        public let id: String, kind: String, text: String
        public let box: Box
    }
    public struct Cell: Codable, Sendable {
        public let id: String, rowStart: Int, rowEnd: Int, columnStart: Int, columnEnd: Int
        public let text: String
        public let box: Box
    }
    public struct Table: Codable, Sendable {
        public let id: String
        public let box: Box
        public let cells: [Cell]
    }
    public let schema: Int
    public let coordinateSystem: String
    public let imageWidth: Int, imageHeight: Int
    public let rawText: String
    public let lines: [Line]
    public let blocks: [Block]
    public let tables: [Table]
    public let structureStatus: String
    public let selectionStateStatus: String
    public init(imageWidth: Int, imageHeight: Int, rawText: String, lines: [Line], blocks: [Block] = [], tables: [Table] = []) {
        schema = 1; coordinateSystem = "normalized-bottom-left-on-oriented-raster"
        self.imageWidth = imageWidth; self.imageHeight = imageHeight; self.rawText = rawText
        self.lines = lines; self.blocks = blocks; self.tables = tables
        structureStatus = "detected_unverified; Markdown may misalign cells or join independent columns"
        selectionStateStatus = "not_extracted; printed yes/no alternatives do not establish a selected checkbox"
    }
}

public struct DocumentPageEvidence: Codable, Sendable {
    public let page: Int
    public let text: String
    public let provider: String
    public let analysis: ImageBatchRecord?
    public let error: String?
    public init(page: Int, text: String, provider: String, analysis: ImageBatchRecord? = nil, error: String? = nil) {
        self.page = page; self.text = text; self.provider = provider; self.analysis = analysis; self.error = error
    }
}
