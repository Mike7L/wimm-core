import XCTest
import CoreGraphics
import WimmDomain
@testable import WimmInfrastructure

final class ImageBatchStoreTests: XCTestCase {
    /// What a reading may replace is tested in Rust (`note_change/tests.rs`).
    func testPicturesOfANoteAndAPictureThatIsOneAreStored() throws {
        let folder = try openTestLibrary(), note = folder.appendingPathComponent("voice.m4a")
        try Data().write(to: note)
        let a = folder.appendingPathComponent("voice_screen1.png"), b = folder.appendingPathComponent("voice_screen3.png")
        try putSidecar(["transcription": ["transcript":"Original voice"], "ocr": ["text":"Earlier screenshot OCR"]], for: note)
        let ta = LibraryImageInventory.Target(note: note.path, image: a.path, kind: .screenshot)
        let tb = LibraryImageInventory.Target(note: note.path, image: b.path, kind: .screenshot)
        XCTAssertEqual(try ImageBatchStore.apply([(ta,record(a,"First screen")),(tb,record(b,"Third screen"))], to: note),2)
        var meta = try read(note)
        let ocr = try XCTUnwrap(meta["ocr"] as? [String:Any]), text = try XCTUnwrap(ocr["text"] as? String)
        XCTAssertEqual((meta["transcription"] as? [String:Any])?["transcript"] as? String,"Original voice")
        XCTAssertTrue(text.contains("First screen")); XCTAssertTrue(text.contains("Third screen"))
        XCTAssertEqual((ocr["images"] as? [[String:Any]])?.count,2)
        XCTAssertTrue(((ocr["previousRuns"] as? [[String:Any]]) ?? []).contains { $0["text"] as? String == "Earlier screenshot OCR" })

        let photo = folder.appendingPathComponent("photo.png")
        try Data().write(to: photo)
        let target = LibraryImageInventory.Target(note:photo.path,image:photo.path,kind:.standalone)
        XCTAssertEqual(try ImageBatchStore.apply([(target,record(photo,"New image OCR"))],to:photo),1)
        meta = try read(photo)
        XCTAssertEqual((meta["transcription"] as? [String:Any])?["transcript"] as? String,"New image OCR")
        XCTAssertEqual(((meta["ocr"] as? [String:Any])?["imageAnalysis"] as? [String:Any])?["source"] as? String,"Recordings/photo.png")
    }
    func testInventoryIncludesScreenGapsAndNoOldFormAttachments() async throws {
        let dir = FileStore.recordingsDirectory(), token = "TEST-"+UUID().uuidString
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let names = [token+".m4a",token+"_screen1.png",token+"_screen3.heic",token+"_Attach_photo.jpg"]
        let files = names.map { dir.appendingPathComponent($0) }
        defer { for file in files { try? FileManager.default.removeItem(at:file) } }
        for file in files { try Data().write(to:file) }
        let inventory = await LibraryImageInventory.scan(), own = inventory.targets.filter { $0.note.map { URL(fileURLWithPath:$0).lastPathComponent == files[0].lastPathComponent } ?? false }
        XCTAssertEqual(Set(own.map(\.image)),Set(files.dropFirst().dropLast().map { $0.resolvingSymlinksInPath().path }), "Actual owned fixture targets: \(inventory.targets.filter { $0.image.contains(token) })")
        XCTAssertEqual(own.filter { $0.kind == .screenshot }.count,2)
        // One note = one media: the old-form file belongs to no note beside it.
        let attach = files[3].resolvingSymlinksInPath().path
        XCTAssertFalse(own.contains { $0.image == attach })
    }
    func testStandaloneCannotOverwriteAudio() throws {
        let note = try openTestLibrary().appendingPathComponent("voice.m4a")
        try Data().write(to: note)
        try putSidecar(["transcription": ["transcript":"Voice stays"]], for: note)
        let target = LibraryImageInventory.Target(note: note.path, image: note.path, kind: .standalone)
        XCTAssertThrowsError(try ImageBatchStore.apply([(target,record(note,"Wrong image text"))],to:note))
        XCTAssertEqual((try read(note)["transcription"] as? [String:Any])?["transcript"] as? String,"Voice stays")
    }
    #if os(macOS)
    func testCLIApplyBacksUpAndResumesWithoutRewriting() throws {
        let binary = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/WimmCLI")
        guard FileManager.default.isExecutableFile(atPath:binary.path) else { throw XCTSkip("CLI not built") }
        guard let core = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else { throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library") }
        let folder = try fixture(), library = folder.appendingPathComponent("library"), run = folder.appendingPathComponent("run")
        defer { try? FileManager.default.removeItem(at:folder) }
        let recordings = library.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at:recordings,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:run.appendingPathComponent("results"),withIntermediateDirectories:true)
        let note = recordings.appendingPathComponent("photo.png")
        try Data("image fixture".utf8).write(to:note)
        try putSidecar(["custom":"KEEP", "ocr":["text":"Old OCR"]], for:note)
        let original = try Data(contentsOf:FileStore.metadataURL(forRecordingURL:note))
        let target = LibraryImageInventory.Target(note:note.path,image:note.path,kind:.standalone)
        let inventory = LibraryImageInventory.Inventory(targets:[target],notes:1,excludedPreviews:0,missingAttachments:0)
        try JSONEncoder().encode(inventory).write(to:run.appendingPathComponent("manifest.json"))
        var result = ImageBatchRecord(source:note.path,sourceSHA256:try ImageBatchRecord.hash(note),engine:"vision")
        result.vision = record(note,"New OCR").vision
        try JSONEncoder().encode(result).write(to:run.appendingPathComponent("results/"+ImageBatchRecord.id(for:note.path)+".json"))
        func launch() throws {
            let child = Process(); child.executableURL = binary
            child.arguments = ["photos","apply-results","--run",run.path,"--apply"]
            var env = ProcessInfo.processInfo.environment; env["WIMM_BASE_DIR"] = library.path; env["WIMM_TEST_MODE"] = "1"; env["WIMM_CORE_LIBRARY"] = core
            child.environment = env; child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
            try child.run(); child.waitUntilExit(); XCTAssertEqual(child.terminationStatus,0)
        }
        try launch()
        XCTAssertEqual((try read(note)["ocr"] as? [String:Any])?["text"] as? String,"New OCR")
        let backups = try FileManager.default.contentsOfDirectory(at:run.appendingPathComponent("sidecar-backups"),includingPropertiesForKeys:nil)
        XCTAssertEqual(backups.count,1); XCTAssertEqual(try Data(contentsOf:backups[0]),original)
        let saved = try Data(contentsOf:FileStore.metadataURL(forRecordingURL:note))
        try launch(); XCTAssertEqual(try Data(contentsOf:FileStore.metadataURL(forRecordingURL:note)),saved)
    }
    #endif
    func testTinyImageIsAnExplicitSkippedCheck() async throws {
        let context = try XCTUnwrap(CGContext(data:nil,width:5,height:42,bitsPerComponent:8,bytesPerRow:20,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        let analysis = try await VisionDocumentAndSceneExtractor.analyze(image:XCTUnwrap(context.makeImage()))
        XCTAssertTrue(analysis.issues.contains("image_too_small_for_recognition"))
        XCTAssertNil(analysis.sceneObservation);XCTAssertTrue(analysis.ocrText.isEmpty)
        var result = ImageBatchRecord(source:"tiny.gif",sourceSHA256:"test",engine:"mlx")
        result.vision = analysis
        XCTAssertTrue(result.isComplete) // Complete disposition, not a healthy semantic detector result.
        XCTAssertNil(result.caption)
    }
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true); return url
    }
    private func read(_ note:URL) throws -> [String:Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:FileStore.metadataURL(forRecordingURL:note))) as? [String:Any])
    }
    private func record(_ image:URL,_ text:String) -> ImageBatchRecord {
        var result = ImageBatchRecord(source:image.path,sourceSHA256:"test",engine:"vision")
        result.vision = VisionImageAnalysis(ocrText:text,scene:nil,sceneObservation:nil,codes:[],detectedData:[],isDenseDocument:true,documentEngine:"test",issues:[])
        return result
    }
}
