import AppKit
import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

final class StudioNoteRoutingTests: XCTestCase {
    private func entry(_ file: URL) -> StudioLibraryNote {
        StudioLibraryNote(Note(id: UUID(), index: 0, fileURL: file, fileCreated: Date(), start: 0, end: 0,
                               text: "Заметка", isFailed: false, hasRaw: false, title: "Источник"))
    }

    func testOriginalAndSidecarLinksResolveToTheSameNoteIncludingFragments() throws {
        let note = entry(URL(fileURLWithPath: "/tmp/studio-routing/заметка с пробелами.m4a"))
        let index = StudioNoteLink.index([note])
        var audio = URLComponents(url: note.fileURL, resolvingAgainstBaseURL: false)!
        audio.fragment = "t=4.2-11.8"
        XCTAssertEqual(StudioNoteLink.resolve(try XCTUnwrap(audio.url), in: index)?.id, note.id)
        let meta = FileStore.metadataURL(forRecordingURL: note.fileURL)
        XCTAssertEqual(StudioNoteLink.resolve(meta, in: index)?.id, note.id)
    }

    func testSameBasenameElsewhereAndWebURLsNeverOpenTheWrongNote() throws {
        let first = entry(URL(fileURLWithPath: "/tmp/first/note.txt"))
        let second = entry(URL(fileURLWithPath: "/tmp/second/note.txt"))
        let index = StudioNoteLink.index([first, second])
        XCTAssertEqual(StudioNoteLink.resolve(first.fileURL, in: index)?.id, first.id)
        XCTAssertEqual(StudioNoteLink.resolve(second.fileURL, in: index)?.id, second.id)
        XCTAssertNil(StudioNoteLink.resolve(URL(fileURLWithPath: "/tmp/unrelated/note.txt"), in: index))
        XCTAssertNil(StudioNoteLink.resolve(try XCTUnwrap(URL(string: "https://example.com/note.txt")), in: index))
    }

    func testVoiceAndNoteCommentReferencesResolveLibraryPaths() throws {
        for prefix in ["voice:", "note:"] {
            let url = try XCTUnwrap(StudioNoteLink.referenceURL("\(prefix)Recordings/example.m4a.meta.json#t=4.2-11.8"))
            XCTAssertEqual(url, FileStore.resolveRelativePath("Recordings/example.m4a.meta.json").standardizedFileURL)
            XCTAssertNil(url.fragment)
        }
        XCTAssertNil(StudioNoteLink.referenceURL("https://example.com/note.txt"))
    }

    @MainActor
    private func windowModel() -> StudioWindowModel {
        let name = "StudioNoteRoutingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return StudioWindowModel(defaults: defaults)
    }

    /// Every path (rows, timeline, `[S…]`, Alyona's links, the HUD) opens a note the same
    /// way: it becomes the selected note and opens in the note list, which comes back.
    @MainActor
    func testOpenSelectsTheNoteAndShowsTheNoteList() {
        let model = windowModel()
        model.setVisible(.notes, false)
        let note = entry(URL(fileURLWithPath: "/tmp/studio-routing/a.txt"))
        model.open(note)
        XCTAssertEqual(model.selectedNoteID, note.id)
        XCTAssertTrue(model.isVisible(.notes))
        XCTAssertNil(model.noteRequest)
        model.closeNote()
        XCTAssertNil(model.selectedNote)
    }

    /// The old note window refused to close mid-edit; the list keeps the rule: another
    /// note, folding the open one, or hiding the list waits until the editor has saved its draft.
    @MainActor
    func testAChangeOfNoteWaitsForAnOpenEditor() throws {
        let model = windowModel()
        let first = entry(URL(fileURLWithPath: "/tmp/studio-routing/first.txt"))
        let second = entry(URL(fileURLWithPath: "/tmp/studio-routing/second.txt"))
        model.open(first)
        model.setEditingNote(true)

        model.open(second)
        XCTAssertEqual(model.selectedNoteID, first.id, "The edited note stays until its draft is saved")
        guard case .select(let waiting) = try XCTUnwrap(model.noteRequest).action else { return XCTFail() }
        XCTAssertEqual(waiting?.id, second.id)
        model.setEditingNote(false)
        XCTAssertEqual(model.selectedNoteID, second.id)
        XCTAssertNil(model.noteRequest)

        model.setEditingNote(true)
        model.setVisible(.notes, false)
        XCTAssertTrue(model.isVisible(.notes), "The list is not hidden under an open editor")
        model.dropNoteRequest()
        model.setEditingNote(false)
        XCTAssertTrue(model.isVisible(.notes), "A dropped request (failed save, keep editing) is not applied")

        model.setEditingNote(true)
        model.closeNote()
        XCTAssertEqual(model.selectedNoteID, second.id, "The edited note stays open until its draft is saved")
        model.setEditingNote(false)
        XCTAssertNil(model.selectedNoteID)

        model.open(second)
        model.setEditingNote(true)
        model.setVisible(.notes, false)
        model.setEditingNote(false)
        XCTAssertFalse(model.isVisible(.notes))
        XCTAssertEqual(model.selectedNoteID, second.id)
    }

    /// Reopening the note being edited keeps the editor: no request, nothing to save.
    @MainActor
    func testReopeningTheEditedNoteKeepsTheEditor() {
        let model = windowModel()
        let note = entry(URL(fileURLWithPath: "/tmp/studio-routing/same.txt"))
        model.open(note)
        model.setEditingNote(true)
        model.open(note)
        XCTAssertNil(model.noteRequest)
        XCTAssertEqual(model.selectedNoteID, note.id)
    }
}
