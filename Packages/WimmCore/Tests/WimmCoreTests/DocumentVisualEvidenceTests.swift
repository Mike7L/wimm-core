import XCTest
import AppKit
import PDFKit
import ImageIO
import UniformTypeIdentifiers
import WimmDomain
@testable import WimmInfrastructure

final class DocumentVisualEvidenceTests: XCTestCase {
    private func folder() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:path,withIntermediateDirectories:true);return path
    }
    private func image(_ url: URL) throws {
        // Explicit top-to-bottom pixels: red upper half, blue lower half.
        var bytes = [UInt8](repeating:0,count:100*100*4)
        for y in 0..<100 { for x in 0..<100 { let i=(y*100+x)*4;bytes[i+(y<50 ? 0 : 2)]=255;bytes[i+3]=255 } }
        let provider = try XCTUnwrap(CGDataProvider(data:Data(bytes) as CFData))
        let raster = try XCTUnwrap(CGImage(width:100,height:100,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:400,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.last.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil))
        CGImageDestinationAddImage(dest,raster,nil);XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
    func testVisualCropUsesBottomLeftCoordinatesAndDoesNotModifyOriginal() throws {
        let dir = try folder();defer { try? FileManager.default.removeItem(at:dir) }
        let url=dir.appendingPathComponent("image.png");try image(url)
        let before=try ImageBatchRecord.hash(url)
        let result=try NotePicture.draw(url,page:1,crop:CGRect(x:0,y:0,width:1,height:0.5))
        let source=try XCTUnwrap(CGImageSourceCreateWithData(result.jpeg as CFData,nil))
        let decoded=try XCTUnwrap(CGImageSourceCreateImageAtIndex(source,0,nil))
        let context=try XCTUnwrap(CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(decoded,in:CGRect(x:0,y:0,width:1,height:1))
        let pixel=try XCTUnwrap(context.data).assumingMemoryBound(to:UInt8.self)
        XCTAssertGreaterThan(pixel[2],220);XCTAssertLessThan(pixel[0],30)
        XCTAssertEqual(try ImageBatchRecord.hash(url),before)
        XCTAssertThrowsError(try NotePicture.draw(url,page:2,crop:nil))
        XCTAssertThrowsError(try NotePicture.draw(url,page:1,crop:CGRect(x:-0.1,y:0,width:1,height:1)))
    }
    func testLegacyCaptionDoesNotAcquireCurrentModelIdentity() throws {
        var record=ImageBatchRecord(source:"legacy.png",sourceSHA256:nil,engine:"mlx")
        record.caption=try LocalPhotoModel.decode(Data(#"{"caption":"A test object.","seconds":1,"peak_memory_gb":1,"generation_tokens":3,"finish_reason":"stop"}"#.utf8))
        XCTAssertTrue(record.model.contains("legacy"));XCTAssertFalse(record.model.contains(LocalPhotoModel.identifier))
        record.stampCaptionRun()
        XCTAssertEqual(record.modelSnapshot?.maxTokens,128)
        XCTAssertEqual(record.modelSnapshot?.identifier,LocalPhotoModel.identifier)
    }
    func testTinyImageIsAnExplicitlySkippedCheck() async throws {
        let context = try XCTUnwrap(CGContext(data:nil,width:5,height:42,bitsPerComponent:8,bytesPerRow:20,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        let analysis = try await VisionDocumentAndSceneExtractor.analyze(image:XCTUnwrap(context.makeImage()))
        XCTAssertTrue(analysis.issues.contains("image_too_small_for_recognition"))
        XCTAssertNil(analysis.sceneObservation);XCTAssertTrue(analysis.ocrText.isEmpty)
    }
}
