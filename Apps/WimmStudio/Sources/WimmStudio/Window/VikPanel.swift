import AppKit
import SwiftUI
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// The «Алёна» panel: a second view of the same `VikAssistant` the HUD shows.
/// The feed only displays today's saved exchanges (`VikReply`); nothing in it
/// is ever attached to a request. A typed question goes through `ask(text:)`.
/// A spoken question is dictated into the input field and sent on the pause as
/// before; editing it there makes it a typed question (`takeOverDictation`).
struct VikPanel: View {
    let vik: VikAssistant
    let capture: CaptureSession
    let recentNotes: RecentNotes
    let panels: StudioWindowModel
    let openModelsWindow: @MainActor () -> Void

    @State private var feed: [VikReply] = []
    @State private var draft = ""
    @State private var showTasks = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            if vik.enabled, vik.secretaryOffer != nil || vik.workSession != nil {
                VStack(spacing: 8) {
                    if let offer = vik.secretaryOffer { offerBanner(offer) }
                    if let work = vik.workSession { workBanner(work) }
                }
                .frame(maxWidth: Self.columnWidth)
                .padding(.horizontal, 16)
                .padding(.top, 10)
            }
            if vik.enabled, !panels.privateMode {
                if !vik.tasks.shownPhoneDrafts.isEmpty {
                    // One card of any length fits whole; more scroll, so the input stays on screen.
                    ScrollView { VStack(spacing: 8) { phoneDraftCards } }
                        .frame(maxHeight: 380)
                        .fixedSize(horizontal: false, vertical: true)
                }
                taskCard
            }
            stream
            inputBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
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
        HStack(spacing: 10) {
            AlyonaAvatar(size: 30, active: vik.isResponding || vik.phase == .listening)
            VStack(alignment: .leading, spacing: 1) {
                Text("Алёна")
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                HStack(spacing: 4) {
                    Image(systemName: phaseIcon)
                        .font(.system(size: 9.5, weight: .semibold))
                        .symbolEffect(.variableColor.iterative, isActive: phaseAnimates)
                    Text(vik.enabled ? vik.status : "выключена")
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(.system(size: 11))
                .foregroundStyle(vik.phase == .failed ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                .help(vik.enabled ? vik.status : "Алёна выключена")
            }
            Spacer(minLength: 8)
            if vik.phase == .listening, !vik.request.isEmpty {
                HeaderButton(symbol: "paperplane.fill", tint: .accentColor, help: "Отправить запрос Алёне") {
                    vik.sendNow()
                }
            }
            if vik.isResponding || vik.phase == .listening {
                HeaderButton(symbol: "stop.fill", help: "Остановить Алёну") { vik.cancel() }
            }
            if vik.enabled, !panels.privateMode {
                HeaderButton(symbol: "checklist", help: "Поручения") { showTasks.toggle() }
                    .popover(isPresented: $showTasks) { taskHistory }
            }
            HeaderButton(symbol: "gearshape", help: "Настройки Алёны (⌘,)", action: openModelsWindow)
            HeaderButton(symbol: capture.isRecording ? "stop.circle.fill" : "mic.fill", tint: .red,
                         filled: capture.isRecording,
                         help: capture.isRecording
                             ? "Остановить запись (⌥W)"
                             : "Начать запись (⌥W): вопрос голосом начинается со слова «Алёна»") {
                capture.toggle()
            }
            .disabled(capture.isBusy || capture.isSending)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
    }

    /// Task drafts an outside assistant saved through the phone relay. The words are
    /// not the user's, so the whole text is shown; only this card's button starts one.
    @ViewBuilder private var phoneDraftCards: some View {
        let drafts = vik.tasks.shownPhoneDrafts
        let folder = (vik.codeTaskFolder.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        ForEach(drafts.prefix(3)) { item in
            BannerCard(symbol: "iphone") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Черновик с телефона" + Self.phoneDraftClient(item)).bold()
                    Text(item.created.formatted(date: .abbreviated, time: .shortened) + " · " + Self.phoneDraftLife(item))
                        .foregroundStyle(.secondary)
                    Text("Текст составил внешний помощник. Прочитайте его целиком (строк: \(Self.phoneDraftLines(item))).")
                    // As tall as the text, up to the limit; longer text scrolls.
                    ScrollView { Text(verbatim: item.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 200)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(folder.isEmpty ? "Папка для поручений не выбрана: укажи её в настройках Алёны." : folder)
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    Text("Агент получит задание и доступ к проекту. Используется лимит agy.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Запустить") {
                            Task { await vik.phoneDraftButton(start: item.id, shown: item.text) }
                        }.buttonStyle(.borderedProminent)
                        Button("В корзину") {
                            // The note left the library: only a full pass drops its entry.
                            Task { if await vik.phoneDraftButton(trash: item.id) { recentNotes.reload() } }
                        }
                    }
                }
                .font(.callout)
            }.padding(.horizontal)
        }
        if drafts.count > 3 {
            Text("ещё \(drafts.count - 3)").font(.callout).foregroundStyle(.secondary).padding(.horizontal)
        }
    }

    /// Said on the card, so a text longer than its window is known to go on.
    private static func phoneDraftLines(_ item: PhoneTaskDraft.Item) -> Int {
        item.text.unicodeScalars.reduce(1) { $1.value == 0x0A ? $0 + 1 : $0 }
    }

    private static func phoneDraftClient(_ item: PhoneTaskDraft.Item) -> String {
        switch item.client {
        case "claude": return " · Claude"
        case "chatgpt": return " · ChatGPT"
        default: return ""
        }
    }

    private static func phoneDraftLife(_ item: PhoneTaskDraft.Item, now: Date = Date()) -> String {
        let left = item.created.addingTimeInterval(PhoneTaskDraft.lifetime).timeIntervalSince(now)
        return left < 3600 ? "исчезнет меньше чем через час" : "исчезнет через \(Int(left / 3600)) ч"
    }

    @ViewBuilder private var taskCard: some View {
        if let request = vik.tasks.draft?.request {
            BannerCard(symbol: "paperplane") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(request.conversation == nil ? "Поручение Antigravity" : "Продолжение в Antigravity").bold()
                    Text(request.folder.path).foregroundStyle(.secondary).textSelection(.enabled)
                    ScrollView { Text(verbatim: request.prompt).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 84)
                    Text("Агент получит задание и доступ к проекту. Используется лимит agy.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Запустить") { vik.taskButton(.start) }.buttonStyle(.borderedProminent)
                        Button("Отменить") { vik.taskButton(.cancel) }
                    }
                }
                .font(.callout)
            }.padding(.horizontal)
        } else if let job = vik.tasks.current {
            HStack {
                if vik.tasks.running { ProgressView().controlSize(.small) }
                Button("Antigravity · " + job.state.rawValue) { showTasks = true }
                Text(verbatim: job.prompt).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !vik.tasks.pending.isEmpty {
                    Text("В очереди: \(vik.tasks.pending.count)")
                    if !vik.tasks.running { Button("Возобновить") { vik.taskButton(.resume) } }
                }
                if vik.tasks.running { Button("Остановить") { vik.taskButton(.cancel) } }
            }
            .padding(.horizontal).padding(.vertical, 6).controlSize(.small)
        }
    }

    private var taskHistory: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if vik.enabled && !panels.privateMode {
                    ExecutionPanel(vik: vik)
                    Divider()
                }
                Text("Поручения Antigravity").font(.headline)
                Text("«Задача для Antigravity» и текст поручения. «Продолжи Antigravity» добавит запрос к последнему ответу. Для запуска скажи «Алёна, запусти Antigravity».")
                    .foregroundStyle(.secondary)
                if let warning = vik.tasks.warning { Text(warning).foregroundStyle(.orange) }
                ForEach(vik.tasks.jobs) { job in
                    Divider()
                    Text(job.state.rawValue + " · " + job.created.formatted()).bold()
                    if job.state == .queued {
                        Button("Снять с очереди") { vik.tasks.removePending(job.id) }
                    }
                    Text("Запуск " + job.id.uuidString).font(.caption)
                    if let session = job.conversation { Text("Сессия " + session).font(.caption) }
                    Text(job.folder.path).foregroundStyle(.secondary)
                    Text(verbatim: job.prompt).bold()
                    Text(verbatim: job.report)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding().textSelection(.enabled)
        }.frame(width: 490, height: 520)
    }

    private var phaseIcon: String {
        switch vik.phase {
        case .idle: return "circle.fill"
        case .listening: return "waveform"
        case .finishing, .thinking: return "ellipsis"
        case .speaking: return "speaker.wave.2.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var phaseAnimates: Bool {
        switch vik.phase {
        case .listening, .speaking, .thinking, .finishing: return true
        case .idle, .failed: return false
        }
    }

    private func offerBanner(_ offer: VikSecretaryOffer) -> some View {
        BannerCard(symbol: "tray.full.fill") {
            VStack(alignment: .leading, spacing: 8) {
                Text(offer.question)
                    .font(.system(size: 12.5, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Запустить") { vik.answerSecretaryOffer(run: true) }
                        .buttonStyle(.borderedProminent)
                    Button("Не сейчас") { vik.answerSecretaryOffer(run: false) }
                }
                .controlSize(.small)
            }
        }
    }

    /// «Работаем вместе»: the task and the one control, ending it.
    private func workBanner(_ work: VikWorkSession) -> some View {
        BannerCard(symbol: "person.2.fill") {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Работаем вместе с \(work.startedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(work.task)
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("Закончить") { vik.endWorkSession() }
                    .controlSize(.small)
            }
        }
    }

    // MARK: Feed

    private var stream: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if feed.isEmpty, !showsCurrent {
                        emptyState
                    } else {
                        dayLabel
                    }
                    ForEach(feed) { saved in
                        exchange(time: saved.date, typed: saved.typed, request: saved.request,
                                 answer: saved.answer, error: nil, live: false)
                            .id(saved.file)
                    }
                    if showsCurrent {
                        exchange(time: nil, typed: vik.isTextExchange,
                                 request: vik.request.isEmpty && vik.phase == .listening ? "…" : vik.request,
                                 answer: vik.answer, error: vik.errorMessage, live: true)
                            .id(Self.currentID)
                    }
                }
                .frame(maxWidth: Self.columnWidth)
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: scrollKey) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    if showsCurrent { proxy.scrollTo(Self.currentID, anchor: .bottom) }
                    else if let last = feed.last { proxy.scrollTo(last.file, anchor: .bottom) }
                }
            }
        }
    }

    private static let currentID = "vik-current"

    /// The exchange in progress, or a finished one the feed does not hold (not saved, failed, stopped).
    /// A saved one shows only in the feed, also while its last sentences are still spoken.
    /// A question still being dictated is in the input field, not in the feed.
    private var showsCurrent: Bool {
        if dictating { return false }
        if let saved = vik.savedReply, feed.contains(where: { $0.file == saved.path }) { return false }
        return vik.phase != .idle || !vik.request.isEmpty
    }

    private var scrollKey: String { "\(feed.count)|\(vik.phase)|\(vik.answer.count)" }

    /// Width of the reading column: long answers stay readable in a wide window.
    private static let columnWidth: CGFloat = 760

    private var emptyState: some View {
        VStack(spacing: 10) {
            AlyonaAvatar(size: 52)
            Text("Сегодня вопросов не было")
                .font(.system(size: 14, weight: .semibold, design: .rounded))
            Text("Скажи «Алёна» во время записи или напиши вопрос ниже.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private var dayLabel: some View {
        Text("Сегодня")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .frame(maxWidth: .infinity)
    }

    private func exchange(time: Date?, typed: Bool, request: String, answer: String, error: String?,
                          live: Bool) -> some View {
        let stamp = time.map { $0.formatted(.dateTime.hour().minute()) } ?? "сейчас"
        return VStack(alignment: .leading, spacing: 8) {
            if !request.isEmpty {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(request)
                        .font(.system(size: 12.5))
                        .lineSpacing(2)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.18),
                                    in: UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 14,
                                                               bottomTrailingRadius: 4, topTrailingRadius: 14))
                    HStack(spacing: 4) {
                        Image(systemName: typed ? "keyboard" : "waveform")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(stamp)
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 4)
                }
                .padding(.leading, 60)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            let thinking = live && answer.isEmpty && error == nil && vik.isResponding
            if !answer.isEmpty || thinking || error != nil {
                HStack(alignment: .top, spacing: 8) {
                    AlyonaAvatar(size: 24, active: live && vik.phase == .speaking)
                    VStack(alignment: .leading, spacing: 6) {
                        if !answer.isEmpty {
                            Text(VikReplyText.attributed(answer, noteLabel: noteLabel))
                                .font(.system(size: 13))
                                .lineSpacing(3)
                                .textSelection(.enabled)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 9)
                                .background(answerBubble)
                        } else if thinking {
                            TypingDots()
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(answerBubble)
                        }
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 40)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var answerBubble: some View {
        UnevenRoundedRectangle(topLeadingRadius: 4, bottomLeadingRadius: 14,
                               bottomTrailingRadius: 14, topTrailingRadius: 14)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                UnevenRoundedRectangle(topLeadingRadius: 4, bottomLeadingRadius: 14,
                                       bottomTrailingRadius: 14, topTrailingRadius: 14)
                    .strokeBorder(Color.primary.opacity(0.07))
            )
            .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
    }

    // MARK: Input

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(dictating ? "Алёна слушает…" : "Спросить Алёну текстом…", text: fieldText,
                          axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineLimit(1...6)
                    .focused($fieldFocused)
                    .onChange(of: draft) { _, text in if !text.isEmpty { vik.typingStarted() } }
                    .onSubmit(send)
                    .padding(.vertical, 5)
                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(canSend ? Color.accentColor : Color.secondary.opacity(0.35)))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help(dictating
                      ? "Отправить сейчас, не дожидаясь паузы"
                      : "Отправить вопрос (↩). Микрофон и запись не трогаются.")
            }
            .padding(.leading, 14)
            .padding(.trailing, 5)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(fieldFocused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.1),
                                  lineWidth: fieldFocused ? 1.5 : 1)
            )
            .contentShape(Rectangle())
            .onTapGesture { fieldFocused = true }
            .disabled(!vik.enabled)
            ChatModelMenu(role: .vik, openModelsWindow: openModelsWindow)
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
        }
        .frame(maxWidth: Self.columnWidth)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
    }

    /// A spoken question is being heard: the field shows it as it grows.
    private var dictating: Bool { vik.phase == .listening && !vik.isTextExchange }

    /// The dictated text while she listens, else the typed draft. The first edit
    /// of the dictated text makes it the user's draft: the pause no longer sends it.
    private var fieldText: Binding<String> {
        Binding(
            get: { dictating ? vik.request : draft },
            set: { text in
                if dictating {
                    guard text != vik.request else { return }
                    vik.takeOverDictation()
                }
                draft = text
            }
        )
    }

    private var canSend: Bool {
        if dictating { return vik.enabled && !vik.request.isEmpty }
        return vik.enabled && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            vik.phase != .listening && (!vik.isResponding || vik.isTextExchange)
    }

    private func send() {
        if dictating {
            if canSend { vik.sendNow() }
            return
        }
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

    /// Notes open in their row of the note list. A block link (`[b12]`, numbered by the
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
        let loaded = await Task.detached(priority: .utility) { VikReply.saved(on: Date()) }.value
        // A failed read leaves what is shown.
        if let loaded, loaded != feed { feed = loaded }
    }
}

// MARK: Pieces

/// Alyona's round mark: a warm gradient with her initial; a soft ring while she listens or answers.
private struct AlyonaAvatar: View {
    var size: CGFloat
    var active = false

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(
                colors: [Color(red: 1.0, green: 0.62, blue: 0.45), Color(red: 0.80, green: 0.38, blue: 0.86)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
            Text("А")
                .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .overlay(
            Circle()
                .strokeBorder(Color(red: 0.80, green: 0.38, blue: 0.86).opacity(active ? 0.55 : 0), lineWidth: 2)
                .padding(-3.5)
                .animation(.easeInOut(duration: 0.25), value: active)
        )
        .accessibilityHidden(true)
    }
}

/// A small round icon button for the header.
private struct HeaderButton: View {
    let symbol: String
    var tint: Color = .secondary
    var filled = false
    let help: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.primary.opacity(hovered || filled ? 0.08 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
    }
}

/// A rounded card above the feed (secretary offer, work session).
private struct BannerCard<Content: View>: View {
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 18)
                .padding(.top, 1)
            content
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.accentColor.opacity(0.18)))
    }
}

/// Three pulsing dots while the answer has not started.
private struct TypingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { i in
                    let phase = (sin((t * 5) - Double(i) * 0.9) + 1) / 2
                    Circle()
                        .fill(Color.secondary)
                        .frame(width: 6, height: 6)
                        .opacity(0.3 + 0.6 * phase)
                        .offset(y: -2 * phase)
                }
            }
        }
        .frame(height: 10)
        .accessibilityLabel("Алёна думает")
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
