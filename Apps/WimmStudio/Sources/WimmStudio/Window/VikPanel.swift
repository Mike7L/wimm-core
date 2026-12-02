import AppKit
import SwiftUI
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// The «Алёна» panel: a second view of the same `VikAssistant` the HUD shows.
/// The feed only displays today's saved exchanges (`VikReplyLog`); nothing in it
/// is ever attached to a request. A typed question goes through `ask(text:)`.
struct VikPanel: View {
    let vik: VikAssistant
    let capture: CaptureSession
    let recentNotes: RecentNotes
    let panels: StudioWindowModel
    let openModelsWindow: @MainActor () -> Void

    @State private var feed: [VikReplyLog.Saved] = []
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let offer = vik.secretaryOffer, vik.enabled {
                offerBanner(offer)
                Divider()
            }
            if let work = vik.workSession, vik.enabled {
                workBanner(work)
                Divider()
            }
            stream
            Divider()
            inputBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WindowVisibilityReader { panels.setAlyonaOnScreen($0) })
        .onDisappear { panels.setAlyonaOnScreen(false) }
        .task(id: vik.savedReply) { await reloadFeed() }
        .environment(\.openURL, OpenURLAction { url in
            openReference(url)
            return .handled
        })
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: phaseIcon)
                .foregroundStyle(vik.phase == .failed ? Color.orange : Color.accentColor)
                .frame(width: 18)
            Text(vik.enabled ? vik.status : "Алёна выключена")
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if vik.phase == .listening, !vik.request.isEmpty {
                Button { vik.sendNow() } label: { Image(systemName: "paperplane.fill") }
                    .buttonStyle(.borderless)
                    .help("Отправить запрос Алёне")
            }
            if vik.isResponding || vik.phase == .listening {
                Button { vik.cancel() } label: { Image(systemName: "stop.circle") }
                    .buttonStyle(.borderless)
                    .help("Остановить Алёну")
            }
            Button(action: openModelsWindow) {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("Настройки Алёны (⌘,)")
            Button { capture.toggle() } label: {
                Image(systemName: capture.isRecording ? "stop.circle.fill" : "mic.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .disabled(capture.isBusy || capture.isSending)
            .help(capture.isRecording ? "Остановить запись (⌥W)" : "Начать запись (⌥W): вопрос голосом начинается со слова «Алёна»")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var phaseIcon: String {
        switch vik.phase {
        case .idle: return "sparkles"
        case .listening: return "waveform"
        case .finishing, .thinking: return "ellipsis.bubble"
        case .speaking: return "speaker.wave.2.fill"
        case .failed: return "exclamationmark.bubble"
        }
    }

    private func offerBanner(_ offer: VikSecretaryOffer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(offer.question, systemImage: "tray.full")
                .font(.system(size: 12, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Запустить") { vik.answerSecretaryOffer(.run) }
                    .buttonStyle(.borderedProminent)
                Button("Не сейчас") { vik.answerSecretaryOffer(.decline) }
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.1))
    }

    /// «Работаем вместе»: the task and the one control, ending it.
    private func workBanner(_ work: VikWorkSession) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label("Вместе с \(work.startedAt.formatted(date: .omitted, time: .shortened)): \(work.task)",
                  systemImage: "person.2")
                .font(.system(size: 12, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Закончить") { vik.endWorkSession() }
                .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.1))
    }

    // MARK: Feed

    private var stream: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if feed.isEmpty, !showsCurrent {
                        Text("Сегодня вопросов не было. Скажи «Алёна» во время записи или напиши вопрос ниже.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                    }
                    ForEach(feed) { saved in
                        exchange(time: saved.entry.date, typed: saved.isTyped, request: saved.entry.request,
                                 answer: saved.entry.answer, error: nil)
                            .id(saved.url)
                    }
                    if showsCurrent {
                        exchange(time: nil, typed: vik.isTextExchange,
                                 request: vik.request.isEmpty && vik.phase == .listening ? "…" : vik.request,
                                 answer: vik.answer, error: vik.errorMessage)
                            .id(Self.currentID)
                    }
                }
                .padding(12)
            }
            .onChange(of: scrollKey) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    if showsCurrent { proxy.scrollTo(Self.currentID, anchor: .bottom) }
                    else if let last = feed.last { proxy.scrollTo(last.url, anchor: .bottom) }
                }
            }
        }
    }

    private static let currentID = "vik-current"

    /// The exchange in progress, or a finished one the feed does not hold (not saved, failed, stopped).
    private var showsCurrent: Bool {
        if vik.phase != .idle { return true }
        guard !vik.request.isEmpty else { return false }
        guard let saved = vik.savedReply else { return true }
        return !feed.contains { $0.url == saved }
    }

    private var scrollKey: String { "\(feed.count)|\(vik.phase)|\(vik.answer.count)" }

    private func exchange(time: Date?, typed: Bool, request: String, answer: String, error: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: typed ? "keyboard" : "waveform")
                    .font(.system(size: 9, weight: .bold))
                Text(time.map { $0.formatted(.dateTime.hour().minute()) } ?? "сейчас")
            }
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            if !request.isEmpty {
                Text(request)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !answer.isEmpty {
                Text(VikReplyText.attributed(answer, noteLabel: noteLabel))
                    .font(.system(size: 12.5))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }
            if let error {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Input

    private var inputBar: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(alignment: .bottom, spacing: 6) {
                TextField("Спросить Алёну текстом…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)
                    .focused($fieldFocused)
                    .onChange(of: draft) { _, text in if !text.isEmpty { vik.typingStarted() } }
                    .onSubmit(send)
                Button(action: send) { Image(systemName: "paperplane.fill") }
                    .buttonStyle(.borderless)
                    .disabled(!canSend)
                    .help("Отправить вопрос (↩). Микрофон и запись не трогаются.")
            }
            .disabled(!vik.enabled)
            ChatModelMenu(role: .vik, openModelsWindow: openModelsWindow)
                .foregroundStyle(.secondary)
        }
        .padding(10)
    }

    private var canSend: Bool {
        vik.enabled && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            vik.phase != .listening && (!vik.isResponding || vik.isTextExchange)
    }

    private func send() {
        guard canSend, vik.ask(text: draft) else { return }
        draft = ""
        fieldFocused = true
    }

    // MARK: Links and feed

    private func note(id: String) -> StudioLibraryNote? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return recentNotes.allNotes.first { $0.id == uuid }
    }

    private func noteLabel(_ id: String) -> String? {
        guard let note = note(id: id) else { return nil }
        let date = note.absoluteDate
        return Calendar.current.isDateInToday(date)
            ? "заметка \(date.formatted(.dateTime.hour().minute()))"
            : "заметка \(date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))"
    }

    /// Notes open in the note panel. A block link (`[b12]`, numbered by the
    /// secretary's reader, not by the document view) only shows the document, as in the HUD.
    private func openReference(_ url: URL) {
        guard url.scheme == VikReplyText.scheme else {
            NSWorkspace.shared.open(url)
            return
        }
        if url.host == "note" {
            if let entry = note(id: url.lastPathComponent) { panels.open(entry) }
        } else {
            panels.setVisible(.document, true)
        }
    }

    private func reloadFeed() async {
        let loaded = await Task.detached(priority: .utility) { VikReplyLog.saved(on: Date()) }.value
        if loaded != feed { feed = loaded }
    }
}

/// Reports whether the window holding this view is visible on screen: ordered
/// in, not minimized, and not fully covered (`occlusionState`).
private struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) { view.onChange = onChange }

    final class ReaderView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { report(); return }
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
            report()
        }

        private func report() {
            let onScreen = window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
            onChange?(onScreen)
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}
