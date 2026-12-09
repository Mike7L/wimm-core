import XCTest
@testable import WimmStudio

@MainActor
final class StudioPanelsTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "StudioPanelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testFirstLaunchShowsDocumentAndTimelineUnlessTheOldSwitchHidTheTimeline() {
        XCTAssertEqual(StudioWindowModel(defaults: defaults()).visible, [.document, .timeline])
        let hidden = defaults()
        hidden.set(false, forKey: StudioWindowModel.legacyTimelineKey)
        XCTAssertEqual(StudioWindowModel(defaults: hidden).visible, [.document])
    }

    func testVisibilityAndWidthsSurviveARelaunchAndEveryPanelCanBeHidden() {
        let store = defaults()
        let model = StudioWindowModel(defaults: store)
        model.setVisible(.alyona, true)
        for panel in [StudioPanel.document, .timeline] { model.toggle(panel) }
        model.setWidth(410, for: .alyona)
        model.storeWidth(of: .alyona)

        let again = StudioWindowModel(defaults: store)
        XCTAssertEqual(again.shownPanels, [.alyona])
        XCTAssertEqual(again.width(of: .alyona), 410)

        again.setVisible(.alyona, false)
        XCTAssertTrue(StudioWindowModel(defaults: store).shownPanels.isEmpty)
    }

    func testWidthsAreClampedAndFlexiblePanelsHaveNone() {
        let model = StudioWindowModel(defaults: defaults())
        model.setWidth(10, for: .timeline)
        XCTAssertEqual(model.width(of: .timeline), StudioPanel.timeline.minWidth)
        model.setWidth(5_000, for: .notes)
        XCTAssertEqual(model.width(of: .notes), StudioPanel.notes.maxWidth)
        model.setWidth(5_000, for: .alyona)
        XCTAssertEqual(model.width(of: .alyona), StudioPanel.alyona.maxWidth)
        XCTAssertGreaterThan(StudioPanel.notes.maxWidth, StudioPanel.alyona.maxWidth,
                             "The note list holds a whole note: it may grow wider than the other fixed panels")
        model.setWidth(700, for: .document)
        XCTAssertNil(model.width(of: .document))
    }

    func testShortcutsFollowWindowOrder() {
        XCTAssertEqual(StudioPanel.allCases.map(\.shortcut), ["1", "2", "3", "4"])
        XCTAssertEqual(StudioPanel.allCases, [.timeline, .notes, .document, .alyona])
    }

    /// The «Заметка» panel is gone: a stored set that showed it shows the note list,
    /// where notes now open; the next store forgets the old key.
    func testAStoredNotePanelBecomesTheNoteList() {
        let store = defaults()
        store.set(["note", "document"], forKey: StudioWindowModel.visibleKey)
        let model = StudioWindowModel(defaults: store)
        XCTAssertEqual(model.shownPanels, [.notes, .document])
        model.setVisible(.alyona, true)
        XCTAssertEqual(store.stringArray(forKey: StudioWindowModel.visibleKey), ["notes", "document", "alyona"])
    }

    func testSeparatorsResizeTheFixedPanelFacingTheFlexibleOnes() {
        let all = StudioPanelLayout(shown: StudioPanel.allCases)
        XCTAssertEqual(all.resized(between: 0), .init(panel: .timeline, sign: 1))
        XCTAssertEqual(all.resized(between: 1), .init(panel: .notes, sign: 1))
        XCTAssertEqual(all.resized(between: 2), .init(panel: .alyona, sign: -1))

        // No flexible panel shown: the last one fills, the others grow to the right.
        let fixed = StudioPanelLayout(shown: [.timeline, .notes, .alyona])
        XCTAssertTrue(fixed.fills(.alyona))
        XCTAssertFalse(fixed.fills(.notes))
        XCTAssertEqual(fixed.resized(between: 0), .init(panel: .timeline, sign: 1))
        XCTAssertEqual(fixed.resized(between: 1), .init(panel: .notes, sign: 1))
    }

    func testRevealingABlockBringsTheDocumentBack() {
        let model = StudioWindowModel(defaults: defaults())
        model.setVisible(.document, false)
        model.reveal(blockID: 42)
        XCTAssertTrue(model.isVisible(.document))
        XCTAssertEqual(model.revealBlockID, 42)
    }
}
