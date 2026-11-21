import AppKit
import XCTest
@testable import WimmStudio

@MainActor
final class StudioKeyWindowRepairTests: XCTestCase {
    func testPanelsAreLeftAlone() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                            styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.orderFront(nil)
        defer { panel.close() }
        XCTAssertFalse(StudioKeyWindowRepair.shouldMakeKey(panel))
    }

    func testHiddenWindowIsLeftAlone() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        XCTAssertFalse(StudioKeyWindowRepair.shouldMakeKey(window))
    }

    func testBorderlessWindowThatCannotBecomeKeyIsLeftAlone() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        XCTAssertFalse(StudioKeyWindowRepair.shouldMakeKey(window))
    }
}
