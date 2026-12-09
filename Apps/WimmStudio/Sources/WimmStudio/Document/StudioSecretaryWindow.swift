import AppKit
import SwiftUI
import WimmDocumentUI
import WimmInfrastructure
import WimmSecretary

/// What the secretary window needs from the document window that owns the secretary.
/// Closures, not values: the window lives on while the document changes underneath it.
struct SecretaryWindowActions {
    var document: @MainActor () -> URL?
    var pendingThreads: @MainActor () -> Int
    /// False while the document is being edited by hand (Studio) or is not a workspace.
    var canStart: @MainActor () -> Bool
    var answerComments: @MainActor () -> Void
    var runPass: @MainActor () -> Void
    /// The window's questions: reread the queue and the journal, and the document if it changed.
    var refreshQuestions: @MainActor () async -> Void = {}
    /// The loaded document, for "show the changes since this pass".
    var loadedDocument: @MainActor () -> PersonalDocument? = { nil }
    /// A question's `S…` source, opened in its row of the note list.
    var openSource: @MainActor (String) -> Void = { _ in }
    /// Scrolls the document panel to a block (an answered question's paragraph).
    var revealBlock: @MainActor (Int) -> Void = { _ in }
    /// An answer note was saved.
    var answerSaved: @MainActor (URL) -> Void = { _ in }
    /// Narrows the note list to a pass's notes (left out, unfinished, back in the queue).
    var showNotes: @MainActor (StudioWindowModel.NoteSelection) -> Void = { _ in }

    init(document: @escaping @MainActor () -> URL?, pendingThreads: @escaping @MainActor () -> Int,
                canStart: @escaping @MainActor () -> Bool, answerComments: @escaping @MainActor () -> Void,
                runPass: @escaping @MainActor () -> Void) {
        self.document = document; self.pendingThreads = pendingThreads; self.canStart = canStart
        self.answerComments = answerComments; self.runPass = runPass
    }
}

/// Studio's secretary window: settings on the left; on the right the questions
/// that have no place in the document and the answered ones, the queue, the
/// selected run, the run history and the secretary's own journal. It never blocks the document, and closing it
/// never stops a run.
@MainActor
enum SecretaryWindow {
    private static var windows: [ObjectIdentifier: NSWindow] = [:]
    private static var observers: [ObjectIdentifier: NSObjectProtocol] = [:]

    static func show(_ secretary: PersonalDocumentSecretary, inbox: StudioInboxModel, actions: SecretaryWindowActions) {
        let key = ObjectIdentifier(secretary)
        if let window = windows[key] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: SecretaryWindowView(secretary: secretary, inbox: inbox, actions: actions))
        host.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: host)
        window.title = "Секретарь"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1000, height: 740))
        if !window.setFrameUsingName("WimmSecretaryWindow") { window.center() }
        window.setFrameAutosaveName("WimmSecretaryWindow")
        windows[key] = window
        observers[key] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                windows[key] = nil
                if let observer = observers.removeValue(forKey: key) { NotificationCenter.default.removeObserver(observer) }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

struct SecretaryWindowView: View {
    let secretary: PersonalDocumentSecretary
    let inbox: StudioInboxModel
    let actions: SecretaryWindowActions

    init(secretary: PersonalDocumentSecretary, inbox: StudioInboxModel, actions: SecretaryWindowActions) {
        self.secretary = secretary; self.inbox = inbox; self.actions = actions
    }

    @State private var history: [SecretaryRunSummary] = []
    @State private var selectedRunID: String?
    @State private var format = 1
    @State private var formatAvailable = false
    @State private var settingsError: String?
    @State private var showsLog = true
    @State private var expandedPasses: Set<String> = []
    /// The number of the selected run that is opened below its tiles.
    @State private var openPart: SecretaryPassPart?
    @AppStorage("Secretary.budgetUSD") private var budget: Double = 2

    private var workspace: SecretaryWorkspace? { actions.document().flatMap(SecretaryWorkspace.init(document:)) }
    private var selectedRun: SecretaryRunSummary? {
        history.first { $0.id == selectedRunID } ?? history.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(alignment: .top, spacing: 0) {
                ScrollView { settings.padding(16) }
                    .frame(width: 320)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        questionsCard
                        queueCard
                        runCard
                        logSection
                        historySection
                        journalCard
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(minWidth: 860, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: reload)
        .task {
            // Same pace as the document panel's comment reload; the reads skip unchanged files.
            while !Task.isCancelled {
                await actions.refreshQuestions()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onChange(of: secretary.phase) { _, phase in
            if phase == .running { showsLog = true }
            if phase == .finished { reload(); selectedRunID = history.first?.id }
        }
        .onChange(of: selectedRun?.id) { _, _ in openPart = nil }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Секретарь").font(.title2.weight(.semibold))
                Text(workspace?.document.lastPathComponent ?? "Документ не в рабочей папке секретаря")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            status
            let pending = actions.pendingThreads()
            Button("Ответить на комментарии (\(pending))") { actions.answerComments() }
                .disabled(pending == 0 || !startable || secretary.agent == .gemini)
                .help(secretary.agent == .gemini ? "Gemini поддерживает только проход по пакету заметок" : "")
            Button("Запустить проход") { actions.runPass() }
                .buttonStyle(.borderedProminent)
                .disabled(!startable)
            if secretary.isRunning {
                Button("Отменить", role: .cancel) { secretary.cancel() }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var startable: Bool { !secretary.isRunning && workspace != nil && actions.canStart() }

    @ViewBuilder private var status: some View {
        if secretary.isRunning {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                if let start = secretary.startedAt {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        Text("Идёт · " + Self.duration(context.date.timeIntervalSince(start)))
                            .monospacedDigit()
                    }
                } else {
                    Text("Идёт")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
        } else if let error = secretary.errorMessage {
            Label("Не запустился", systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(.orange).help(error)
        }
    }

    // MARK: Settings

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            section("Исполнитель") {
                Picker("Агент", selection: Bindable(secretary).agent) {
                    ForEach(SecretaryAgent.allCases) { Text($0.displayName).tag($0) }
                }
                let options = secretary.agent.modelOptions(including: secretary.model)
                if !options.isEmpty {
                    Picker("Модель", selection: Bindable(secretary).model) {
                        ForEach(options) { Text($0.displayName).tag($0.id) }
                    }
                }
                TextField("Другая модель (id)", text: Bindable(secretary).model)
                    .textFieldStyle(.roundedBorder)
                if secretary.agent == .claude {
                    Stepper(value: $budget, in: 0.5...50, step: 0.5) {
                        Text("Лимит расходов: ") + Text(String(format: "$%.2f", budget)).monospacedDigit()
                    }
                }
            }

            section("Ответ модели") {
                note("Правки (формат 2): модель возвращает короткие правки, источники без добавлений и препятствия. Хост применяет ответ целиком и ведёт учёт.")
            }

            section("Усилие модели") {
                Picker("", selection: Bindable(secretary).effort) {
                    Text("Авто").tag("")
                    Text("Низкое").tag("low")
                    Text("Среднее").tag("medium")
                    Text("Высокое").tag("high")
                }
                .pickerStyle(.segmented).labelsHidden()
                note(secretary.effort.isEmpty
                     ? "Авто: собственная настройка агента; Haiku в формате правок думает с высоким усилием."
                     : "Задано вручную для всех запусков из приложения. Выше усилие — дольше и дороже ответ.")
            }

            section("Пакет") {
                SecretaryPacketSizeControl(value: Bindable(secretary).packetSourceKB, label: "Размер пакета",
                                           hint: "Объём заметок за один проход. Крупная заметка может идти отдельно, до двойного лимита.",
                                           unit: "КБ")
                SecretaryPacketFormatControl(format: Bindable(secretary).packetFormat)
            }

            if let settingsError {
                Text(settingsError).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            note("Перед запуском документ копируется в docs/.backups. В приватном режиме запуск запрещён.")
        }
        .disabled(secretary.isRunning)
    }

    // MARK: Questions

    /// Open questions with no `[Q…]` marker and no cited paragraph, and the
    /// answers the secretary has not read yet. Questions with a place are
    /// cards beside their paragraph in the document panel.
    @ViewBuilder private var questionsCard: some View {
        let unplaced = inbox.openQuestions.filter { inbox.questionBlocks[$0.number] == nil }
        let answered = inbox.answeredQuestions
        if !unplaced.isEmpty || !answered.isEmpty {
            card("Вопросы") {
                if !unplaced.isEmpty {
                    note("Без привязки к абзацу. Ответ — обычная заметка «По Q… — …», её прочтёт следующий проход.")
                    ForEach(unplaced) { question in
                        StudioQuestionCard(inbox: inbox, question: question,
                                           onOpenSource: actions.openSource, onAnswered: actions.answerSaved)
                    }
                }
                if !answered.isEmpty {
                    Text("Отвеченные — ждут секретаря").font(.subheadline.weight(.semibold))
                        .padding(.top, unplaced.isEmpty ? 0 : 6)
                    ForEach(answered) { question in
                        StudioQuestionCard(inbox: inbox, question: question, answered: true,
                                           onOpenSource: actions.openSource, onAnswered: actions.answerSaved,
                                           onReveal: inbox.questionBlocks[question.number].map { block in { actions.revealBlock(block) } })
                    }
                }
            }
        }
    }

    // MARK: Queue

    private var queueCard: some View {
        let record = secretary.record ?? history.first?.record
        let queues = record?.hostQueues
        return card("Очередь") {
            HStack(spacing: 8) {
                tile(record?.remainingNotes, "осталось заметок")
                tile(queues?.waitingForText, "ждут текста")
                tile(queues?.waitingForViewing, "ждут просмотра")
                tile(queues?.unfinished, "не доделано")
                tile(queues?.skipped, "пропущено")
            }
            note(record == nil ? "Запусков ещё не было." : "По последнему запуску; «—» — запуск этого не сообщил.")
        }
    }

    // MARK: Selected run

    @ViewBuilder private var runCard: some View {
        if let run = selectedRun {
            card(run.id == history.first?.id ? "Последний запуск" : "Запуск") {
                runHeader(run)
                if let digest = run.digest { passView(run, digest: digest) }
                if let record = run.record {
                    if let summary = record.result?.summary ?? record.finalText, !summary.isEmpty {
                        Text(summary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if let error = record.error, record.outcome != .succeeded {
                        Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).lineLimit(8)
                    }
                    ForEach(record.findings, id: \.self) { finding in
                        Label(finding, systemImage: "exclamationmark.triangle").font(.caption)
                            .foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if let requeued = record.requeuedNotes, !requeued.isEmpty {
                        note("Возвращены в очередь из-за пропавших ссылок: \(requeued.count)")
                    }
                }
                HStack {
                    Button("Папка запуска") { NSWorkspace.shared.activateFileViewerSelecting([run.directory]) }
                    if let backup = run.record?.backup, let root = workspace?.root {
                        Button("Резервная копия") {
                            NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(backup)])
                        }
                    }
                }
                .controlSize(.small)
            }
        } else if let error = secretary.errorMessage {
            card("Последний запуск") {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private func runHeader(_ run: SecretaryRunSummary) -> some View {
        let record = run.record
        let ok = record?.outcome == .succeeded && (record?.findings.isEmpty ?? true) && (run.edits?.accepted ?? true)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(ok ? .green : .orange)
                Text(Self.outcomeTitle(record?.outcome)).font(.headline)
                Text(Self.kindTitle(record?.kind)).foregroundStyle(.secondary)
                Spacer()
                if let cost = record?.costUSD {
                    Text(String(format: "$%.2f", cost)).font(.headline).monospacedDigit()
                } else {
                    Text("цена неизвестна").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(Self.facts(run)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    /// The pass as numbers; a number opens what is behind it. Notes go to the
    /// note list, questions and document edits open below the tiles.
    private func passView(_ run: SecretaryRunSummary, digest: SecretaryPassDigest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            note(SecretaryPassText.notes(digest))
            SecretaryPassStrip(digest: digest, selected: openPart) { pick($0, run: run, digest: digest) }
            if let edits = run.edits {
                if !edits.accepted {
                    Label("Ответ отклонён целиком" + (edits.rejection.map { ": \($0)" } ?? ""), systemImage: "xmark.octagon")
                        .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                }
                if edits.lazyReply {
                    note("Ответ без правок со слишком длинными списками: источники остались в очереди.")
                }
            }
            if let part = openPart {
                Divider()
                switch part {
                case .questions: passQuestions(digest)
                case .changed, .added: passChanges(part, run: run)
                case .leftOut, .unfinished, .returned: EmptyView()
                }
            }
        }
    }

    private func pick(_ part: SecretaryPassPart, run: SecretaryRunSummary, digest: SecretaryPassDigest) {
        if let selection = SecretaryPassText.selection(part, of: run, digest: digest) {
            actions.showNotes(selection)
            return
        }
        openPart = openPart == part ? nil : part
        if openPart == .changed || openPart == .added, let backup = inbox.runBackups[run.id], inbox.baseline != backup {
            inbox.select(backup, document: actions.loadedDocument())
        }
    }

    /// The pass's new questions as the same cards the document shows.
    @ViewBuilder private func passQuestions(_ digest: SecretaryPassDigest) -> some View {
        ForEach(digest.questions, id: \.self) { number in
            if let question = inbox.openQuestions.first(where: { $0.number == number }) {
                StudioQuestionCard(inbox: inbox, question: question,
                                   onOpenSource: actions.openSource, onAnswered: actions.answerSaved,
                                   onReveal: inbox.questionBlocks[number].map { block in { actions.revealBlock(block) } })
            } else if let question = inbox.answeredQuestions.first(where: { $0.number == number }) {
                StudioQuestionCard(inbox: inbox, question: question, answered: true,
                                   onOpenSource: actions.openSource, onAnswered: actions.answerSaved,
                                   onReveal: inbox.questionBlocks[number].map { block in { actions.revealBlock(block) } })
            } else {
                note("Q\(number) — в открытых вопросах его уже нет.")
            }
        }
    }

    /// The document against its copy from before the pass (the comparison the
    /// 📝 markers use): the paragraphs of one kind, each a jump to its place.
    @ViewBuilder private func passChanges(_ part: SecretaryPassPart, run: SecretaryRunSummary) -> some View {
        if let backup = inbox.runBackups[run.id] {
            if inbox.baseline != backup || inbox.isComputing {
                HStack(spacing: 6) { ProgressView().controlSize(.small); note("Сравниваю документ с копией до прохода…") }
            } else {
                let kind: StudioInbox.Change.Kind = part == .changed ? .edited : .added
                let changes = inbox.diff.changes.filter { $0.kind == kind }
                let removals = part == .changed ? inbox.diff.removals : []
                if run.id != history.first?.id {
                    note("Сравнение идёт с текущим документом: здесь и правки более поздних проходов.")
                }
                if changes.isEmpty && removals.isEmpty {
                    note("Таких абзацев в сравнении нет.")
                }
                ForEach(changes.prefix(Self.changeRows)) { change in
                    changeRow(section: change.section, previous: change.previous, text: change.text) { actions.revealBlock(change.blockID) }
                }
                ForEach(removals.prefix(max(0, Self.changeRows - changes.count))) { removal in
                    changeRow(section: removal.section, previous: removal.text, text: nil,
                              reveal: removal.nearBlockID.map { block in { actions.revealBlock(block) } })
                }
                if changes.count + removals.count > Self.changeRows {
                    note("И ещё \(changes.count + removals.count - Self.changeRows): они помечены 📝 в документе.")
                }
            }
        } else {
            note("Копии документа до этого прохода нет: правки не с чем сравнить.")
        }
        if part == .changed, let deleted = run.edits?.deleted, !deleted.isEmpty {
            DisclosureGroup("Удалённый текст этого прохода (\(deleted.count))") { entries(deleted) }
        }
    }

    private static let changeRows = 40

    private func changeRow(section: String?, previous: String?, text: String?, reveal: (() -> Void)?) -> some View {
        Button { reveal?() } label: {
            VStack(alignment: .leading, spacing: 2) {
                if let section, !section.isEmpty {
                    Text(section).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if let previous, !previous.isEmpty {
                    Text(previous).font(.caption).strikethrough().foregroundStyle(.secondary).lineLimit(3)
                }
                if let text {
                    Text(text).font(.callout).lineLimit(3)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reveal == nil)
        .help(reveal == nil ? "" : "Показать абзац в документе")
    }

    private func entries(_ list: [SecretaryRunSummary.Edits.Entry]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(list, id: \.self) { entry in
                (Text(entry.source).bold() + Text(entry.detail.map { " — \($0)" } ?? ""))
                    .font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Log and history

    @ViewBuilder private var logSection: some View {
        if !secretary.log.isEmpty {
            DisclosureGroup("Журнал текущего запуска (\(secretary.log.count))", isExpanded: $showsLog) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(secretary.log.enumerated()), id: \.offset) { index, event in
                                Text(Self.line(event)).font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(event.kind == .error ? Color.red : (event.kind == .info ? .secondary : .primary))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).id(index)
                            }
                        }
                        .padding(8)
                    }
                    .frame(height: 220)
                    .background(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                    .onChange(of: secretary.log.count) { _, count in
                        if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var historySection: some View {
        if !history.isEmpty {
            card("История") {
                VStack(spacing: 0) {
                    ForEach(history) { run in
                        historyRow(run)
                        if run.id != history.last?.id { Divider() }
                    }
                }
            }
        }
    }

    private func historyRow(_ run: SecretaryRunSummary) -> some View {
        let selected = run.id == selectedRun?.id
        let record = run.record
        return Button {
            selectedRunID = run.id
        } label: {
            HStack(spacing: 10) {
                Circle().fill(Self.outcomeColor(run)).frame(width: 8, height: 8)
                Text(run.startedAt.map(Self.dateText) ?? run.id).monospacedDigit().frame(width: 120, alignment: .leading)
                Text(Self.kindTitle(record?.kind)).frame(width: 90, alignment: .leading)
                Text(Self.shortModel(record?.model)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let digest = run.digest {
                    Text(SecretaryPassText.brief(digest)).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(record?.costUSD.map { String(format: "$%.2f", $0) } ?? "—")
                    .monospacedDigit().frame(width: 56, alignment: .trailing)
            }
            .font(.callout)
            .padding(.vertical, 6).padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor.opacity(0.15) : .clear))
        }
        .buttonStyle(.plain)
    }

    /// `secretary/change_log.md`: what each pass did, in the secretary's words,
    /// including passes run outside Studio. "История" above lists only
    /// Studio's runs (`secretary/runs`), so both stay.
    @ViewBuilder private var journalCard: some View {
        if !inbox.passes.isEmpty {
            card("Журнал секретаря") {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(inbox.passes.prefix(15)) { pass in
                        journalRow(pass)
                        if pass.id != inbox.passes.prefix(15).last?.id { Divider() }
                    }
                }
            }
        }
    }

    private func journalRow(_ pass: StudioInbox.Pass) -> some View {
        let expanded = expandedPasses.contains(pass.id)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(pass.date).monospacedDigit()
                Text(pass.label).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
            }
            .font(.callout)
            Text(pass.summary).font(.caption).foregroundStyle(.secondary)
                .lineLimit(expanded ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .onTapGesture { if !expandedPasses.insert(pass.id).inserted { expandedPasses.remove(pass.id) } }
            if let id = pass.runID, let backup = inbox.runBackups[id] {
                Button(inbox.baseline == backup ? "Документ показывает правки с этого прохода" : "Показать в документе правки с этого прохода") {
                    inbox.select(backup, document: actions.loadedDocument())
                }
                .buttonStyle(.link).font(.caption)
                .disabled(inbox.baseline == backup)
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 6)
    }

    // MARK: Pieces

    private func reload() {
        guard let workspace else { history = []; formatAvailable = false; return }
        history = SecretaryRunHistory.recent(workspace)
        format = SecretaryResponseFormatSetting.current(workspace)
        formatAvailable = SecretaryResponseFormatSetting.isAvailable(workspace)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.07)))
    }

    private func tile(_ value: Int?, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value.map(String.init) ?? "—").font(.title2.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Formatting

    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM HH:mm"
        return formatter.string(from: date)
    }

    static func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    static func facts(_ run: SecretaryRunSummary) -> String {
        guard let record = run.record else { return run.id }
        var parts: [String] = []
        if let start = run.startedAt { parts.append(dateText(start)) }
        parts.append(shortModel(record.model))
        if let start = parse(record.startedAt), let end = parse(record.finishedAt) {
            parts.append(duration(end.timeIntervalSince(start)))
        }
        if record.tokensIn != nil || record.tokensOut != nil {
            parts.append("токены \(record.tokensIn.map(String.init) ?? "?") → \(record.tokensOut.map(String.init) ?? "?")")
        }
        if let workflow = record.workflow { parts.append(workflow) }
        return parts.joined(separator: " · ")
    }

    static func shortModel(_ model: String?) -> String {
        guard let model, !model.isEmpty else { return "модель по умолчанию" }
        return model.replacingOccurrences(of: "models/", with: "").replacingOccurrences(of: "claude-", with: "")
    }

    static func outcomeTitle(_ outcome: SecretaryRunRecord.Outcome?) -> String {
        switch outcome {
        case .succeeded: "Завершён"
        case .incomplete: "Не завершён"
        case .cancelled: "Отменён"
        case .failed: "Ошибка"
        case nil: "Без итога"
        }
    }

    static func kindTitle(_ kind: SecretaryRunKind?) -> String {
        switch kind {
        case .comments: "комментарии"
        case .pass: "проход"
        default: ""
        }
    }

    static func outcomeColor(_ run: SecretaryRunSummary) -> Color {
        switch run.record?.outcome {
        case .succeeded: (run.record?.findings.isEmpty ?? true) && (run.edits?.accepted ?? true) ? .green : .orange
        case .incomplete, .cancelled: .orange
        case .failed: .red
        case nil: .secondary
        }
    }

    static func line(_ event: SecretaryEvent) -> String {
        let mark = switch event.kind { case .info: "·"; case .text: "›"; case .tool: "⚙"; case .error: "!" }
        return "\(mark) \(event.message)"
    }
}
