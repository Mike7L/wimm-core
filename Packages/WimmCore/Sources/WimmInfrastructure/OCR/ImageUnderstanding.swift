import Foundation
import CoreGraphics
import WimmDomain

/// Reads one picture on the device.
public enum ImageUnderstanding {
    public static func extract(_ image: URL, engine: DocumentOCREngine) async throws -> ImageBatchRecord {
        guard engine == .vision || engine == .mlx else { throw LocalPhotoModel.Failure.unsupported }
        let start = Date(), hash = try ImageBatchRecord.hash(image)
        let raster = try LocalPhotoInput.load(image,minimumSide:1)
        return try await extractRaster(raster,source:image,sourceSHA256:hash,engine:engine,startedAt:start)
    }

    static func extractRaster(_ raster: CGImage, source: URL, sourceSHA256: String,
                              engine: DocumentOCREngine, startedAt: Date = Date()) async throws -> ImageBatchRecord {
        var record = ImageBatchRecord(source:source.standardizedFileURL.resolvingSymlinksInPath().path,sourceSHA256:sourceSHA256,engine:engine.rawValue)
        if engine == .mlx, min(raster.width,raster.height) >= 8 {
            let result = try await LocalPhotoOCRProvider().extract(image:raster)
            record.vision = result.vision; record.caption = result.caption
            record.stampCaptionRun()
        } else { record.vision = try await VisionDocumentAndSceneExtractor.analyze(image:raster) }
        guard try ImageBatchRecord.hash(source) == sourceSHA256 else { throw CocoaError(.fileReadUnknown) }
        record.seconds = Date().timeIntervalSince(startedAt); record.completedAt = ISO8601.string(from:Date())
        return record
    }
}
