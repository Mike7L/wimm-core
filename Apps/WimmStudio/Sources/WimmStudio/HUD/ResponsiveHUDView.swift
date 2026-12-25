import AppKit
import SwiftUI
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// Pure responsive layout rules for the single-form HUD, testable at any (W, H).
struct ResponsiveHUDLayout: Equatable {
    static let barHeight: CGFloat = 38
    static let timerMinWidth: CGFloat = 135
    static let sendMinWidth: CGFloat = 160
    static let micSourceMinWidth: CGFloat = 210
    static let actionsMinWidth: CGFloat = 250
    static let micModeMinWidth: CGFloat = 290
    static let textMinWidth: CGFloat = 480
    static let listFadeSpan: CGFloat = 24

    let width: CGFloat
    let height: CGFloat

    var controlBarHeight: CGFloat { min(height, Self.barHeight) }
    var listHeight: CGFloat { max(0, height - Self.barHeight) }
    var listOpacity: Double { Double(min(1, max(0, (listHeight - 6) / Self.listFadeSpan))) }
    var showsTimer: Bool { width >= Self.timerMinWidth }
    var showsSend: Bool { width >= Self.sendMinWidth }
    var showsMicSource: Bool { width >= Self.micSourceMinWidth }
    var showsLeadingActions: Bool { width >= Self.actionsMinWidth }
    var showsMicMode: Bool { width >= Self.micModeMinWidth }
    var showsCaptions: Bool { false }
    /// The stream is readable above the bar; the bar then repeats none of it.
    var showsList: Bool { listHeight >= 24 }
    var showsStatusText: Bool { width >= Self.textMinWidth && !showsList }
}

/// One window, one view tree, continuous 2D size:
/// - Bottom control bar (38pt) is always pinned at the bottom and sheds/reveals
///   elements smoothly as `width` changes (down to just the mic switch at 76pt).
/// - Stream list occupies `max(0, height - 38)` above the bar and never leaves
///   the SwiftUI hierarchy, so resizing to a bar/pill and back never resets
///   scroll state or view identity.
struct ResponsiveHUDView: View {
    let capture: CaptureSession
    let recentNotes: RecentNotes
    let onOpenDocument: () -> Void
    var onOpenNote: (URL) -> Void = { _ in }
    var onOpenWeb: (() -> Void)?
    var onOpenList: (() -> Void)?
    var island: HUDIslandModel?
    var vik: VikAssistant?
    var vikShownElsewhere: @MainActor () -> Bool
    var onSaveQuickNote: (@MainActor (@escaping @MainActor () async throws -> [URL]) -> Void)?

    @State private var clockNow = Date()
    @State private var dialogue = HUDDialogue()
    @State private var expandedVikRequest: String?
    /// False once the user scrolls up; new text then stays put until they
    /// scroll back to the end or start a recording.
    @State private var followsTail = true
    /// The top row when an older page was asked for; kept in view when it lands.
    @State private var olderPageAnchor: UUID?

    private static let bottomAnchorID = "hud-stream-bottom"
    private static let vikReplyID = "hud-vik-reply"

    init(
        capture: CaptureSession,
        recentNotes: RecentNotes,
        onOpenDocument: @escaping () -> Void,
        onOpenNote: @escaping (URL) -> Void = { _ in },
        onOpenWeb: (() -> Void)? = nil,
        onOpenList: (() -> Void)? = nil,
        island: HUDIslandModel? = nil,
        vik: VikAssistant? = nil,
        vikShownElsewhere: @escaping @MainActor () -> Bool = { false },
        onSaveQuickNote: (@MainActor (@escaping @MainActor () async throws -> [URL]) -> Void)? = nil
    ) {
        self.capture = capture
        self.recentNotes = recentNotes
        self.onOpenDocument = onOpenDocument
        self.onOpenNote = onOpenNote
        self.onOpenWeb = onOpenWeb
        self.onOpenList = onOpenList
        self.island = island
        self.vik = vik
        self.vikShownElsewhere = vikShownElsewhere
        self.onSaveQuickNote = onSaveQuickNote
        island?.onTapPill = { [capture] in capture.toggle() }
    }

    /// When the island is attached to the top screen edge, the control bar sits
    /// at the top of the panel so the record switch stays right where the pill was.
    var placesControlBarAtTop: Bool {
        island?.isEnabled == true && island?.edge == .top
    }

    var body: some View {
        Group {
            if let island, island.isEnabled {
                islandBody(island)
            } else {
                plainBody
            }
        }
        .focusEffectDisabled()
        .preferredColorScheme(.dark)
        .task(id: capture.isRecording) {
            guard capture.isRecording else { return }
            clockNow = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                clockNow = Date()
            }
        }
    }

    private var plainBody: some View {
        let shape = hudShape(cornerRadius: 9, islandEdge: nil)
        return GeometryReader { geo in
            mainContent(size: geo.size)
        }
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Color.black.opacity(0.42)
            }
        }
        .clipShape(shape)
        .overlay(borderOverlay(shape: shape, collapsed: false))
        .overlay(alignment: .top) {
            grabberPill
        }
    }

    private func islandBody(_ island: HUDIslandModel) -> some View {
        let inContainer = island.isExpanded || island.isMorphing
        let t = inContainer ? island.morphFraction : 0
        let collapsedR = HUDIslandGeometry.thickness / 2
        let radius = collapsedR + (14 - collapsedR) * t
        let shape = hudShape(cornerRadius: radius, islandEdge: island.edge)
        let boxWidth = inContainer
            ? island.collapsedSize.width + (island.expandedSize.width - island.collapsedSize.width) * t
            : island.collapsedSize.width
        let boxHeight = inContainer
            ? island.collapsedSize.height + (island.expandedSize.height - island.collapsedSize.height) * t
            : island.collapsedSize.height
        let boxX = inContainer
            ? island.collapsedOrigin.x + (island.expandedOrigin.x - island.collapsedOrigin.x) * t
            : 0
        let boxY = inContainer
            ? island.collapsedOrigin.y + (island.expandedOrigin.y - island.collapsedOrigin.y) * t
            : 0
        let edgeAlignment = islandContentAlignment(for: island.edge)

        return Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                mainContent(size: island.expandedSize)
                    .frame(width: island.expandedSize.width, height: island.expandedSize.height)
                    .opacity(Double(t))
                    .allowsHitTesting(island.isExpanded)
                    .frame(width: boxWidth, height: boxHeight, alignment: edgeAlignment)
                    .overlay {
                        if island.showsPill || island.isMorphing {
                            islandPill(island)
                                .opacity(Double(1 - t))
                                .allowsHitTesting(false)
                        }
                    }
                    .background {
                        ZStack {
                            Rectangle().fill(.ultraThinMaterial)
                            Color.black.opacity(0.42)
                        }
                    }
                    .clipShape(shape)
                    .overlay(borderOverlay(shape: shape, collapsed: island.showsPill && !island.isMorphing))
                    .overlay(alignment: placesControlBarAtTop ? .bottom : .top) {
                        grabberPill
                            .opacity(Double(t))
                    }
                    .offset(x: boxX, y: boxY)
            }
            .clipped()
    }

    private var grabberPill: some View {
        Capsule()
            .fill(.white.opacity(0.45))
            .frame(width: 26, height: 3)
            .padding(placesControlBarAtTop ? .bottom : .top, 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func islandContentAlignment(for edge: HUDIslandEdge) -> Alignment {
        switch edge {
        case .top: .top
        case .bottom: .bottom
        case .left: .leading
        case .right: .trailing
        }
    }

    /// Island forms are attached to a screen edge: square on that side,
    /// rounded on the free side (like the notch). Plain HUD keeps its rounded rectangle.
    private func hudShape(cornerRadius r: CGFloat, islandEdge: HUDIslandEdge?) -> UnevenRoundedRectangle {
        guard let islandEdge else {
            return UnevenRoundedRectangle(
                cornerRadii: .init(topLeading: r, bottomLeading: r, bottomTrailing: r, topTrailing: r),
                style: .continuous
            )
        }
        let radii: RectangleCornerRadii
        switch islandEdge {
        case .top: radii = .init(topLeading: 0, bottomLeading: r, bottomTrailing: r, topTrailing: 0)
        case .bottom: radii = .init(topLeading: r, bottomLeading: 0, bottomTrailing: 0, topTrailing: r)
        case .left: radii = .init(topLeading: 0, bottomLeading: 0, bottomTrailing: r, topTrailing: r)
        case .right: radii = .init(topLeading: r, bottomLeading: r, bottomTrailing: 0, topTrailing: 0)
        }
        return UnevenRoundedRectangle(cornerRadii: radii, style: .continuous)
    }

    /// Collapsed island: the whole pill is the microphone toggle of the bar,
    /// cut to the island's shape. Clicks and hover are handled by the panel.
    private func islandPill(_ island: HUDIslandModel) -> some View {
        CaptureMicToggle(
            capture: capture,
            vik: vik,
            trackSize: CGSize(width: HUDIslandGeometry.length, height: HUDIslandGeometry.thickness),
            vertical: !island.edge.isHorizontal,
            fillsContainer: true,
            interactive: false
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.92))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Expand HUD island")
    }

    private func mainContent(size: CGSize) -> some View {
        let layout = ResponsiveHUDLayout(width: size.width, height: size.height)
        return VStack(spacing: 0) {
            if placesControlBarAtTop {
                controlBar(layout: layout)
                    .frame(maxWidth: .infinity, minHeight: layout.controlBarHeight, maxHeight: layout.controlBarHeight)
            }

            streamList(reservesCorner: collapsesFromListCorner(layout))
                .frame(maxWidth: .infinity, minHeight: layout.listHeight, maxHeight: layout.listHeight)
                .clipped()
                .opacity(layout.listOpacity)
                .allowsHitTesting(layout.showsList)
                .overlay(alignment: .topTrailing) {
                    if let island, collapsesFromListCorner(layout) {
                        StudioBarButton(icon: "chevron.up.chevron.down",
                                        help: "Collapse to the screen edge") {
                            island.onToggle()
                        }
                        .background(Color.black.opacity(0.35), in: Circle())
                        .padding(.top, 7)
                        .padding(.trailing, 7)
                    }
                }

            if !placesControlBarAtTop {
                controlBar(layout: layout)
                    .frame(maxWidth: .infinity, minHeight: layout.controlBarHeight, maxHeight: layout.controlBarHeight)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    // MARK: - Stream List (always in the view hierarchy)

    /// Her reply is shown once: while the Alyona panel is on screen it lives
    /// there (with the same send/stop/dismiss controls), not in the HUD.
    private var showsVikReply: Bool {
        guard let vik, !vikShownElsewhere() else { return false }
        return !vik.request.isEmpty || vik.phase == .listening || vik.phase == .failed
    }

    /// With the stream open the collapse control sits in its top-right corner,
    /// away from the capture controls; a bare bar keeps it in the bar.
    private func collapsesFromListCorner(_ layout: ResponsiveHUDLayout) -> Bool {
        island?.isEnabled == true && layout.showsList && !placesControlBarAtTop
    }

    private var vikSourceNote: LibraryNote? {
        guard let name = vik?.replySource?.lastPathComponent else { return nil }
        return recentNotes.notes.last { $0.file == name }
    }

    private func replyPlacement(for source: LibraryNote?) -> HUDReplyPlacement {
        guard let vik else { return .hidden }
        return HUDReplyPlacement(listening: vik.phase == .listening, source: vik.replySource,
                                 recording: capture.isRecording ? capture.recordingURL : nil, savedID: source?.id)
    }

    /// `reservesCorner`: the collapse button floats in the top-right corner, so the
    /// rows keep clear of that column instead of running under it.
    private func streamList(reservesCorner: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    if recentNotes.hasOlderHUDNotes {
                        // Scrolling back to the top loads the next older page.
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 4)
                            .onAppear {
                                olderPageAnchor = recentNotes.notes.first?.id
                                recentNotes.showOlderInHUD()
                            }
                    }

                    let visible = showsVikReply
                    let source = visible && vik?.phase != .listening ? vikSourceNote : nil
                    let placement = visible ? replyPlacement(for: source) : .hidden
                    if recentNotes.notes.isEmpty && recentNotes.errorMessage == nil && !capture.isRecording && capture.anchors.isEmpty && !visible {
                        Text(recentNotes.isLoading ? "Loading library…" : "No recent notes")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 16)
                    }

                    // Today's notes, at least the last 30 (`RecentNotes.page`);
                    // the whole library is the timeline (list button in the bar).
                    let active = activeNote?.id
                    ForEach(recentNotes.notes) { note in
                        Group {
                            if let vik, placement == .afterNote(note.id) {
                                vikReply(vik, source: source)
                            } else if visible, let vik,
                                      let turn = dialogue.previous(for: note.fileURL, current: source?.fileURL) {
                                vikReply(vik, source: note, previous: turn)
                            } else {
                                noteRow(note, isActive: note.id == active)
                            }
                        }
                        .id(note.id)
                    }

                    if let vik, placement == .afterNotes {
                        vikReply(vik, source: source)
                    }

                    ForEach(capture.anchors) { anchor in
                        anchorRow(anchor)
                            .id(anchor.id)
                    }

                    if capture.isRecording && placement != .afterLive {
                        liveTranscriptRow
                    }

                    if let vik, placement == .afterLive {
                        vikReply(vik, source: source)
                    }

                    if let error = capture.visibleError ?? (capture.isRecording ? nil : recentNotes.errorMessage) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchorID)
                }
                .padding(.leading, 10)
                .padding(.trailing, reservesCorner ? 34 : 10)
                .padding(.top, 8)
                .padding(.bottom, 4)
            }
            .mask(
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 10)
                    Color.black
                }
            )
            .modifier(TailFollowTracker(followsTail: $followsTail))
            .onChange(of: recentNotes.notes.count) { _, _ in
                followTail(proxy)
            }
            .onChange(of: recentNotes.notes.first?.id) { _, _ in
                // An older page arrived above: keep the row the reader was at.
                guard let anchor = olderPageAnchor else { return }
                olderPageAnchor = nil
                proxy.scrollTo(anchor, anchor: .top)
            }
            .onChange(of: capture.isRecording) { _, recording in
                if recording { recentNotes.resetHUDWindow() }
                followsTail = true
                scrollToBottom(proxy)
            }
            .onChange(of: capture.anchors.count) { _, _ in
                followTail(proxy)
            }
            .onChange(of: capture.liveText) { _, _ in
                followTail(proxy)
            }
            .onChange(of: vik?.savedReply, initial: true) { _, saved in
                guard let vik, let saved, let file = vik.replySource, !vik.answer.isEmpty else { return }
                dialogue.remember(.init(source: file, question: vik.request, answer: vik.answer, saved: saved))
            }
            .onChange(of: vik?.request) { _, request in
                if request?.isEmpty != false && vik?.phase != .listening { dialogue = HUDDialogue() }
                if followsTail && vik?.phase == .listening { scrollToBottom(proxy) }
            }
            .onChange(of: vik?.answer) { _, _ in if followsTail { scrollToVik(proxy) } }
            .onChange(of: vik?.phase) { _, _ in if followsTail { scrollToVik(proxy) } }
            .onAppear {
                scrollToBottom(proxy)
            }
        }
    }

    /// A reply that sits mid-stream is followed itself, not the tail.
    private func scrollToVik(_ proxy: ScrollViewProxy) {
        guard vik?.isResponding == true, showsVikReply, case .afterNote = replyPlacement(for: vikSourceNote)
        else { return scrollToBottom(proxy) }
        proxy.scrollTo(Self.vikReplyID, anchor: .bottom)
    }

    private func followTail(_ proxy: ScrollViewProxy) {
        if followsTail { scrollToBottom(proxy) }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        DispatchQueue.main.async {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    /// The note the HUD is about: the live recording, else the newest note,
    /// which alone is shown in full.
    private var activeNote: LibraryNote? {
        capture.isRecording ? nil : recentNotes.notes.last
    }

    private func noteRow(_ note: LibraryNote, isActive: Bool) -> some View {
        HUDNoteRow(
            note: note,
            isActive: isActive,
            showsTooltip: island?.showsPill != true,
            onOpen: { onOpenNote(note.fileURL) },
            onCopy: { copyText($0) }
        )
    }

    private func vikReply(_ vik: VikAssistant, source: LibraryNote?, previous: HUDDialogue.Turn? = nil) -> some View {
        let elapsed = vik.phase == .listening ? capture.startedAt.map { elapsedString(since: $0, now: clockNow) } : nil
        return HUDReplyRow(vik: vik, source: source, recentNotes: recentNotes, expandedRequest: $expandedVikRequest,
                    onOpenNote: onOpenNote, onOpenDocument: onOpenDocument, copyText: copyText,
                    previous: previous, elapsed: elapsed)
            .id(previous?.saved.path ?? Self.vikReplyID)
    }

    private func anchorRow(_ anchor: VoiceAnchor) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: anchorIcon(anchor.state))
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(anchorColor(anchor.state))
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text("“\(anchor.target.selector.quote)”")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(anchorLabel(anchor.state))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.red.opacity(anchor.state == .listening ? 0.18 : 0.08))
        )
    }

    private var liveTranscriptRow: some View {
        Button {
            if let file = savedTranscriptURL { onOpenNote(file) }
        } label: {
            liveTranscriptContent
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(savedTranscriptURL == nil)
        .help(savedTranscriptURL == nil || island?.showsPill == true ? "" : "Открыть заметку")
        .accessibilityLabel("Открыть последнюю запись")
    }

    private var savedTranscriptURL: URL? {
        guard capture.phase == .idle, !capture.liveText.isEmpty else { return nil }
        return capture.recordingURL
    }

    private var headlineNoteURL: URL? {
        guard capture.errorMessage == nil, capture.phase == .idle else { return nil }
        if !capture.liveText.isEmpty { return savedTranscriptURL }
        return recentNotes.notes.last?.fileURL
    }

    private var livePlaceholder: String {
        guard capture.isRecording else { return "" }
        if capture.inputTrouble { return "Микрофон не даёт звука" }
        switch capture.ownerVoiceStatus {
        case .waitingForOwner: return "Жду твой голос…"
        case .ignoringOtherVoice: return "Другой голос — не записываю"
        case .off, .ownerConfirmed: return "Listening…"
        }
    }

    private var liveIndicatorColor: Color {
        if capture.isWaitingForOwner {
            return capture.ownerVoiceStatus == .ignoringOtherVoice ? .orange : .secondary
        }
        return capture.isRecording ? .red : .green
    }

    private var liveTranscriptContent: some View {
        HStack(alignment: .top, spacing: 7) {
            Circle()
                .fill(liveIndicatorColor)
                .frame(width: 7, height: 7)
                .padding(.top, 4)

            Text(capture.liveText.isEmpty ? livePlaceholder : capture.liveText)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(capture.liveText.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)

            if capture.isRecording, let started = capture.startedAt {
                Text(elapsedString(since: started, now: clockNow))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.red)
                    .padding(.top, 1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(capture.isWaitingForOwner
                      ? Color.white.opacity(0.08)
                      : Color.red.opacity(capture.isRecording ? 0.16 : 0.06))
        )
    }

    // MARK: - Responsive Control Bar

    /// Insert/read actions on the left, Send then Record on the right;
    /// in horizontal island mode the record switch sits centered on the pill anchor.
    @ViewBuilder
    private func controlBar(layout: ResponsiveHUDLayout) -> some View {
        let vikActive = vik.map { $0.isResponding || $0.phase == .listening } ?? false
        let islandHit = island?.isEnabled == true
            ? CGSize(width: HUDIslandGeometry.length, height: layout.controlBarHeight)
            : nil
        if let island, island.isEnabled, island.edge.isHorizontal {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    leadingControlItems(layout: layout, vikActive: vikActive)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                micSwitch(hitSize: islandHit)

                HStack(spacing: 4) {
                    trailingControlItems(layout: layout, vikActive: vikActive)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 6)
        } else if let island, island.isEnabled, island.edge == .left {
            HStack(spacing: 6) {
                micSwitch(hitSize: islandHit)
                leadingControlItems(layout: layout, vikActive: vikActive)
                if !barShowsText(layout: layout, vikActive: vikActive) {
                    Spacer(minLength: 0)
                }
                trailingControlItems(layout: layout, vikActive: vikActive)
            }
            .padding(.horizontal, layout.showsTimer ? 8 : 6)
        } else {
            HStack(spacing: 6) {
                leadingControlItems(layout: layout, vikActive: vikActive)
                if !barShowsText(layout: layout, vikActive: vikActive) {
                    Spacer(minLength: 0)
                }
                trailingControlItems(layout: layout, vikActive: vikActive)
                micSwitch(hitSize: islandHit)
            }
            .padding(.horizontal, layout.showsTimer ? 8 : 6)
        }
    }

    /// Bar text exists only when the stream above is closed.
    private func barShowsText(layout: ResponsiveHUDLayout, vikActive: Bool) -> Bool {
        layout.showsStatusText || (vikActive && layout.showsLeadingActions && !layout.showsList)
    }

    @ViewBuilder
    private func leadingControlItems(layout: ResponsiveHUDLayout, vikActive: Bool) -> some View {
        let vikInBar = vikActive && !layout.showsList
        if layout.showsLeadingActions && !vikInBar {
            HStack(spacing: 2) {
                StudioBarButton(icon: "camera.viewfinder",
                                help: "Screenshot of this screen as a new note (⌥⌘S)") {
                    saveQuickNote { [try await QuickNotes.screenshot()] }
                }
                StudioBarButton(icon: "doc.on.clipboard",
                                help: "Clipboard (image, files or text) as a new note (⌥C)") {
                    saveQuickNote { try QuickNotes.pasteClipboard() }
                }
                // Adding a note and opening a place are different jobs.
                Rectangle()
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 7)
                    .accessibilityHidden(true)
                if let onOpenList {
                    StudioBarButton(icon: "list.bullet",
                                    help: "Все заметки (таймлайн библиотеки)") {
                        onOpenList()
                    }
                }
                StudioBarButton(icon: "doc.text",
                                help: "Open Personal Document") {
                    onOpenDocument()
                }
                if let onOpenWeb {
                    StudioBarButton(icon: "globe",
                                    help: "Открыть Studio в вебе (запустит сервис)") {
                        onOpenWeb()
                    }
                }
            }
        }

        if vikInBar, layout.showsLeadingActions, let vik {
            Image(systemName: capture.isRecording ? "mic.fill" : "mic.slash.fill")
                .font(.system(size: 11))
                .accessibilityLabel(capture.isRecording ? "Записываю" : "Микрофон выключен")
            Text(vik.compactText)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(vik.compactText)
        } else if layout.showsStatusText {
            Button {
                if let file = headlineNoteURL { onOpenNote(file) }
            } label: {
                Text(barHeadline)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(capture.isRecording ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(headlineNoteURL == nil)
            .help(headlineNoteURL == nil || island?.showsPill == true ? "" : "Открыть заметку")
            .accessibilityLabel("Открыть заметку из строки состояния")
        }
    }

    @ViewBuilder
    private func trailingControlItems(layout: ResponsiveHUDLayout, vikActive: Bool) -> some View {
        if !vikActive, layout.showsTimer, !layout.showsList, let started = capture.startedAt, capture.isRecording {
            Text(elapsedString(since: started, now: clockNow))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.red)
        }

        if !vikActive, (layout.showsMicSource || layout.showsMicMode) {
            HUDMicControls(capture: capture, showsSource: layout.showsMicSource, showsMode: layout.showsMicMode)
        }

        if layout.showsSend, let vik, vik.isResponding {
            StudioBarButton(icon: "stop.circle", help: "Остановить ответ Алёны") { vik.cancel() }
        } else if layout.showsSend, let vik, vik.phase == .listening {
            StudioBarButton(icon: "paperplane.fill", help: "Отправить запрос Алёне",
                            isEnabled: !vik.request.isEmpty) { vik.sendNow() }
        } else if layout.showsSend && capture.isRecording {
            StudioBarButton(icon: "paperplane.fill",
                            help: "Send this note and keep recording (⌥X; ⌥S in HUD)",
                            isEnabled: !capture.isSending && capture.recordingURL != nil) {
                Task { await capture.send() }
            }
            .keyboardShortcut("s", modifiers: .option)
        }

        if layout.showsSend, let island, island.isEnabled, !collapsesFromListCorner(layout) {
            StudioBarButton(icon: "chevron.up.chevron.down",
                            help: "Collapse to the screen edge") {
                island.onToggle()
            }
        }
    }

    private func micSwitch(hitSize: CGSize?) -> some View {
        CaptureMicToggle(capture: capture, vik: vik, hitSize: hitSize)
    }

    private func saveQuickNote(_ make: @escaping @MainActor () async throws -> [URL]) {
        if let onSaveQuickNote {
            onSaveQuickNote(make)
            return
        }
        Task { @MainActor in
            do {
                _ = try await make()
                capture.errorMessage = nil
                recentNotes.reload()
            } catch {
                capture.errorMessage = error.localizedDescription
            }
        }
    }

    private var barHeadline: String {
        if let vik, vik.isResponding || vik.phase == .listening { return vik.status }
        if let err = capture.visibleError { return err }
        if !capture.liveText.isEmpty {
            // After a stop the live text stays until the note's file run lands.
            if capture.phase == .idle, let url = capture.recordingURL,
               let note = recentNotes.notes.last(where: { $0.file == url.lastPathComponent }), note.hasFileRun {
                return note.studioTitle
            }
            return capture.liveText
        }
        if let anchor = capture.listeningAnchor {
            return "Commenting: “\(anchor.target.selector.quote)”"
        }
        if capture.isRecording { return livePlaceholder }
        if let last = recentNotes.notes.last { return last.studioTitle }
        return recentNotes.errorMessage ?? "Ready"
    }

    private func borderOverlay(shape: UnevenRoundedRectangle, collapsed: Bool) -> some View {
        let pulse = Int(clockNow.timeIntervalSinceReferenceDate) % 2 == 0
        let width: CGFloat = capture.isRecording && !collapsed ? 2 : 1
        let color: Color = capture.isRecording && !collapsed
            ? Color.red.opacity(pulse ? 0.95 : 0.45)
            : Color.white.opacity(collapsed ? 0.1 : 0.16)
        return shape
            .strokeBorder(color, lineWidth: width)
            .animation(.easeInOut(duration: 0.35), value: pulse)
            .allowsHitTesting(false)
    }

    private func elapsedString(since start: Date, now: Date) -> String {
        let sec = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func anchorIcon(_ state: VoiceAnchor.State) -> String {
        switch state {
        case .listening: "waveform"
        case .transcribing: "ellipsis.circle"
        case .posted: "checkmark.circle.fill"
        case .empty: "minus.circle"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private func anchorColor(_ state: VoiceAnchor.State) -> Color {
        switch state {
        case .listening: .red
        case .transcribing: .orange
        case .posted: .green
        case .empty: .secondary
        case .failed: .red
        }
    }

    private func anchorLabel(_ state: VoiceAnchor.State) -> String {
        switch state {
        case .listening: "Listening for comment…"
        case .transcribing: "Transcribing spoken comment…"
        case .posted(let text): text
        case .empty: "No speech detected for selection"
        case .failed(let msg): msg
        }
    }
}

/// Isolated row view so row-hover and 1 Hz recording clock updates never invalidate
/// sibling rows or the outer HUD hierarchy.
private struct HUDNoteRow: View {
    let note: LibraryNote
    /// The newest note is read in full; older ones show a two-line preview.
    var isActive = false
    let showsTooltip: Bool
    let onOpen: () -> Void
    let onCopy: (String) -> Void

    @State private var isHovered = false
    private static let dateStyle: Date.FormatStyle = .dateTime.day().month(.abbreviated).hour().minute()

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: StudioNoteLabel.icon(note.kind))
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                        .padding(.top, 3)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        // The active note is read in full; the HUD scrolls it.
                        Text(isActive ? note.insertableText ?? note.studioTitle : note.studioTitle)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.primary.opacity(0.88))
                            .lineLimit(isActive ? nil : 2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 5) {
                            Text(note.date.formatted(Self.dateStyle))
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if let label = note.studioTranscriptLabel {
                                Text(label)
                                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(note.hasFileRun ? Color.green.opacity(0.9) : Color.orange.opacity(0.9))
                            }
                        }
                        // Reserved line height for the actions, so hover never reflows the row.
                        .frame(minHeight: 18)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ifShown: showsTooltip, "Открыть заметку")
            .accessibilityLabel("Открыть заметку: \(note.studioTitle)")
        }
        // Actions sit on the date line and only appear on hover: showing them
        // never narrows the text (which made it rewrap and jump) and keeps them
        // out of the list's top corner, where the collapse button lives. They
        // are built only while hovered, not kept in every row at zero opacity.
        .overlay(alignment: .bottomTrailing) {
            if isHovered { hoverActions }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(isHovered ? 0.12 : 0.05))
        )
        .onHover { inside in
            if isHovered != inside { isHovered = inside }
        }
        .contextMenu {
            Button("Открыть заметку", action: onOpen)
            Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([note.fileURL]) }
        }
    }

    private var hoverActions: some View {
        HStack(spacing: 4) {
            if let text = note.shownText {
                Button {
                    onCopy(text)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("Copy note text")
            }

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([note.fileURL])
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Reveal in Finder")
        }
        .foregroundStyle(.secondary)
    }
}

private extension View {
    /// A tooltip only when it is shown at all, instead of an empty `.help("")`.
    @ViewBuilder func help(ifShown shown: Bool, _ text: LocalizedStringKey) -> some View {
        if shown { help(text) } else { self }
    }
}

/// Icon button sized to fit the 38pt bar.
struct StudioBarButton: View {
    let icon: String
    let help: String
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .foregroundStyle(.secondary)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .help(help)
    }
}

/// Decides whether the HUD stream keeps following its newest line. Growing
/// content never turns following off; only the user moving the list up does,
/// and reaching the end again turns it back on.
enum HUDTailFollow {
    static let slack: CGFloat = 24

    static func isAtEnd(offsetY: CGFloat, viewportHeight: CGFloat, contentHeight: CGFloat) -> Bool {
        offsetY + viewportHeight >= contentHeight - slack
    }

    static func next(current: Bool, previousOffsetY: CGFloat, offsetY: CGFloat, atEnd: Bool) -> Bool {
        if atEnd { return true }
        if offsetY < previousOffsetY - 0.5 { return false }
        return current
    }
}

private struct TailFollowTracker: ViewModifier {
    @Binding var followsTail: Bool

    private struct Geometry: Equatable {
        var offsetY: CGFloat
        var atEnd: Bool
    }

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: Geometry.self) { geometry in
                Geometry(
                    offsetY: geometry.contentOffset.y,
                    atEnd: HUDTailFollow.isAtEnd(
                        offsetY: geometry.contentOffset.y,
                        viewportHeight: geometry.containerSize.height,
                        contentHeight: geometry.contentSize.height))
            } action: { old, new in
                let next = HUDTailFollow.next(
                    current: followsTail, previousOffsetY: old.offsetY,
                    offsetY: new.offsetY, atEnd: new.atEnd)
                if next != followsTail { followsTail = next }
            }
        } else {
            content
        }
    }
}
