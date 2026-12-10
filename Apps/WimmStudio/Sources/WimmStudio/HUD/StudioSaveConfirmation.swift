import AppKit
import SwiftUI

/// A receipt for a completed disk save, also visible when the HUD is hidden or tiny.
/// It also carries one standing status line (Алёна's phase): a receipt covers the
/// status for its few seconds, then the status comes back.
@MainActor
final class StudioSaveConfirmation {
    struct Line: Equatable {
        var message: String
        var systemImage: String
        /// Buttons beside the message; only then does the banner take clicks.
        var actions: [Action] = []
        /// Алёна's voice, word by word: the banner then shows the spoken word on a
        /// fixed focus mark and the next one instead of `message`.
        var words: VikSpokenWords.Window?
    }

    struct Action: Equatable {
        var title: String
        var isPrimary = false
        var run: @MainActor () -> Void

        static func == (a: Action, b: Action) -> Bool { a.title == b.title && a.isPrimary == b.isPrimary }
    }

    private var panel: NSPanel?
    private var hosting: NSHostingController<LineView>?
    private var dismissal: Task<Void, Never>?
    private var receipt: Line?
    private var status: Line?

    /// Drops the receipt. A standing status stays.
    func dismiss() {
        dismissal?.cancel()
        dismissal = nil
        receipt = nil
        render()
    }

    func show(count: Int, duration: Duration = .seconds(3)) {
        show(message: count == 1 ? "Сохранено" : "Сохранено заметок: \(count)", duration: duration)
    }

    /// Any short status worth seeing with the HUD hidden; a new one replaces the old.
    func show(message: String, systemImage: String = "checkmark.circle.fill", duration: Duration = .seconds(3)) {
        dismissal?.cancel()
        receipt = Line(message: message, systemImage: systemImage)
        render()
        if let panel {
            NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
        dismissal = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    /// Shown until replaced or cleared with nil; it has no timer of its own.
    func setStatus(_ line: Line?) {
        guard status != line else { return }
        status = line
        if receipt == nil { render() }
    }

    private func render() {
        guard let line = receipt ?? status else {
            hosting = nil
            panel?.contentViewController = nil
            panel?.orderOut(nil)
            panel?.close()
            panel = nil
            return
        }
        let panel = panel ?? makePanel()
        self.panel = panel
        let hosting: NSHostingController<LineView>
        if let current = self.hosting {
            // Same view in place: a status that changes with speech must not blink.
            current.rootView = LineView(line: line)
            hosting = current
        } else {
            hosting = NSHostingController(rootView: LineView(line: line))
            hosting.sizingOptions = []
            panel.contentViewController = hosting
            self.hosting = hosting
        }
        panel.ignoresMouseEvents = line.actions.isEmpty
        let size = hosting.sizeThatFits(in: NSSize(width: line.actions.isEmpty ? 600 : 760, height: 160))
        // The screen is chosen when the banner appears; an update never moves it to another one.
        let screen = (panel.isVisible ? panel.screen : nil)
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let bounds = screen?.visibleFrame {
            panel.setFrame(NSRect(x: bounds.midX - size.width / 2, y: bounds.minY + 60,
                                  width: size.width, height: size.height), display: true)
        }
        panel.orderFrontRegardless()
    }

    struct LineView: View {
        let line: Line

        var body: some View {
            Group {
                if let words = line.words {
                    SpokenWordsView(words: words)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(line.message)
                } else {
                    HStack(spacing: 14) {
                        Label(line.message, systemImage: line.systemImage)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(line.actions, id: \.title) { action in
                            if action.isPrimary {
                                Button(action.title) { action.run() }.buttonStyle(.borderedProminent)
                            } else {
                                Button(action.title) { action.run() }
                            }
                        }
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
                .foregroundStyle(.primary)
                // The word line is meant to be small: it sits under whatever the user reads.
                .padding(.horizontal, line.words == nil ? 22 : 12)
                .padding(.vertical, line.words == nil ? 14 : 7)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: line.words == nil ? 14 : 10))
        }
    }

    /// Speed-reading line: the word being said, its red letter always at the same
    /// place under a small mark, and the next word dimmed after it. The word already
    /// said is not shown (user's decision 2026-12-10: compact). The width never
    /// changes, so the eye and the banner both stay where they are.
    struct SpokenWordsView: View {
        let words: VikSpokenWords.Window
        static let width: CGFloat = 270
        /// Where the red letter starts: room for the few letters before it.
        static let lead: CGFloat = 50
        /// A plain colour: a hierarchical style turns vibrant on the material, and a word
        /// clipped by the edge then came out black.
        private static let dim = Color.primary.opacity(0.38)
        private static let red = Color(red: 0.94, green: 0.33, blue: 0.3)

        var body: some View {
            VStack(spacing: 3) {
                row
                Rectangle().fill(Color.green)
                    .frame(width: Self.width * min(1, max(0, words.progress)), height: 2)
                    .frame(width: Self.width, alignment: .leading)
                    .background(Color.primary.opacity(0.08))
            }
            .frame(width: Self.width)
        }

        private var row: some View {
            let parts = VikSpokenWords.focusParts(of: words.current)
            return HStack(spacing: 0) {
                Text(parts.head).fixedSize().frame(width: Self.lead, alignment: .trailing)
                Text(parts.letter).foregroundStyle(Self.red)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Self.red.opacity(0.7)).frame(width: 1.5, height: 3).offset(y: -2)
                    }
                Text(parts.tail)
                Text(words.next ?? "").foregroundStyle(Self.dim).padding(.leading, 7)
            }
            .font(.system(size: 21, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .frame(width: Self.width, height: 28, alignment: .leading)
            .clipped()
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.88),
                                         .init(color: .clear, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.identifier = NSUserInterfaceItemIdentifier("studio.saveConfirmation")
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        return panel
    }
}
