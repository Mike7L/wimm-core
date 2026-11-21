import AppKit

/// Once the HUD panel (a non-activating panel that can become key) holds key
/// status, a click in the main window no longer makes that window key, so typing
/// in its fields (the «Алёна» question, the note editor) reaches the HUD instead.
/// A click in a regular window that is not key makes it key before the click lands.
@MainActor
enum StudioKeyWindowRepair {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            if let window = event.window, shouldMakeKey(window) { window.makeKey() }
            return event
        }
    }

    /// Panels (the HUD, popovers, the save confirmation) keep AppKit's own behavior.
    static func shouldMakeKey(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && window.isVisible && !window.isKeyWindow && window.canBecomeKey
    }
}
