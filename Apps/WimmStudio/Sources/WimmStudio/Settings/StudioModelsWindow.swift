import AppKit
import SwiftUI
import WimmDocumentUI
import WimmInfrastructure
import WimmSecretary

/// Which model ids a role's picker offers. Pure, so the rules are testable
/// without a window or a network call.
enum StudioModelOptions {
    /// The last Gemini catalog fetched in this process, shared by the Models
    /// window and the chat model menu (in-memory; a relaunch fetches it again).
    @MainActor static var cachedCatalog: [String] = []

    /// Catalog entries a text role can call: Gemini chat models, without the
    /// speech, image, live and embedding variants that share the prefix.
    static func textModels(in catalog: [GeminiModel]) -> [String] {
        let excluded = ["tts", "image", "live", "embedding", "audio"]
        return catalog
            .filter { $0.supportedGenerationMethods.contains("generateContent") }
            .map(\.id)
            .filter { id in
                let lower = id.lowercased()
                return lower.hasPrefix("gemini-") && !excluded.contains { lower.contains($0) }
            }
            .sorted()
    }

    /// An id a cloud re-run may use: not empty and not an on-device model
    /// (`TranscriptKind.ofModel` files an empty id under cloud).
    static func isCloudTranscriber(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && TranscriptKind.ofModel(trimmed) == .cloud
    }

    /// The current choice and the built-in defaults are always offered, so the
    /// picker shows the truth before the catalog loads, offline and in private mode.
    static func list(catalog: [String], current: String, defaults: [String]) -> [String] {
        var seen = Set<String>()
        return ([current] + defaults + catalog)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

enum StudioSettingsTab: Hashable {
    case alyona
    case models
    case permissions
    case maintenance
}

@MainActor
@Observable
final class StudioSettingsState {
    var tab: StudioSettingsTab = .alyona
}

/// Studio's Settings window (`⌘,`): Alyona (brain, voice, behavior), Models
/// by task (secretary, «Ангел и Демон», note analysis, cloud transcription)
/// System Permissions, and Maintenance (manual disk cleanup).
/// Live text and on-device Parakeet are tied to their protocol and device and
/// are not offered here on purpose.
@MainActor
enum ModelsWindow {
    private static var window: NSWindow?
    private static let state = StudioSettingsState()

    static func show(secretary: PersonalDocumentSecretary, vik: VikAssistant,
                     capture: CaptureSession, tab: StudioSettingsTab? = nil) {
        if let tab { state.tab = tab }
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let host = NSHostingController(rootView: ModelsWindowView(secretary: secretary, vik: vik,
                                                                  capture: capture, state: state))
        host.sizingOptions = []
        let made = NSWindow(contentViewController: host)
        made.title = "Настройки"
        made.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        made.isReleasedWhenClosed = false
        made.setContentSize(NSSize(width: 540, height: 680))
        if !made.setFrameUsingName("WimmModelsWindow") { made.center() }
        made.setFrameAutosaveName("WimmModelsWindow")
        window = made
        NSApp.activate(ignoringOtherApps: true)
        made.makeKeyAndOrderFront(nil)
    }
}

struct ModelsWindowView: View {
    let secretary: PersonalDocumentSecretary
    let vik: VikAssistant
    let capture: CaptureSession
    let state: StudioSettingsState

    @State private var catalog: [String] = []
    @State private var catalogNote: String?
    @State private var vikModel = ModelSelection.vikModel
    @State private var vikThinking = ChatThinking.current(for: .vik)
    @State private var vikVoice = VikVoice.selectedVoice
    @State private var vikVoiceSpeed = VikVoice.speed
    @State private var angelVoice = ShoulderSpeaker.angel.selectedVoiceID
    @State private var demonVoice = ShoulderSpeaker.demon.selectedVoiceID
    @AppStorage("WimmStudio.readerVoiceID") private var readerVoice = TTSVoiceChoice.autoID
    @State private var conversation = ModelSelection.conversationModel
    @State private var shouldersThinking = ChatThinking.current(for: .shoulders)
    @State private var analysis = ModelSelection.model(for: .think)
    @State private var cloud = ModelsWindowView.cloudModel()

    /// What a cloud re-run uses: the stored model when it is a cloud one, else the default.
    private static func cloudModel() -> String {
        TranscriptKind.cloud.retranscriptionModel() ?? ModelSelection.defaultGeminiModel
    }

    var body: some View {
        TabView(selection: Bindable(state).tab) {
            alyonaTab
                .tabItem { Label("Алёна", systemImage: "sparkles") }
                .tag(StudioSettingsTab.alyona)
            modelsTab
                .tabItem { Label("Модели", systemImage: "cpu") }
                .tag(StudioSettingsTab.models)
            StudioPermissionsTab()
                .tabItem { Label("Разрешения", systemImage: "lock.shield") }
                .tag(StudioSettingsTab.permissions)
            MaintenanceTab(secretaryRunning: secretary.isRunning)
                .tabItem { Label("Обслуживание", systemImage: "wrench.and.screwdriver") }
                .tag(StudioSettingsTab.maintenance)
        }
        .frame(minWidth: 460, minHeight: 480)
        .onAppear(perform: syncFromDefaults)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            syncFromDefaults()
        }
        .task { await loadCatalog() }
    }

    private var alyonaTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                role("Мозг", note: "Модели Gemini или Claude. Claude оплачивается по токенам с баланса Anthropic Console и требует ключ. Усилие определяет, сколько Алёна размышляет перед ответом.") {
                    ModelField(current: vikModel,
                               options: StudioModelOptions.list(catalog: ModelSelection.claudeConversationModels + catalog,
                                                                current: vikModel,
                                                                defaults: [ModelSelection.defaultConversationModel]),
                               accepts: ModelSelection.isVikModel) { id in
                        if ModelSelection.setVikModel(id) { vikModel = ModelSelection.vikModel }
                    }
                    if ModelSelection.isClaudeModel(vikModel) { AnthropicKeyField() }
                    Picker("Усилие", selection: Binding(get: { vikThinking }, set: {
                        ChatThinking.set($0, for: .vik); vikThinking = $0
                    })) {
                        ForEach(ChatThinking.allCases) { Text($0.title).tag($0) }
                    }
                }

                role("Голос", note: "TeraTTSv2 работает локально на устройстве (пока нейросеть загружается, звучит системный русский голос). Системные голоса macOS отвечают сразу.") {
                    TTSVoicePicker("Голос", selection: Binding(get: { vikVoice }, set: {
                        VikVoice.selectedVoice = $0
                        vikVoice = VikVoice.selectedVoice
                        vik.prepareVoice()
                    }), defaultChoice: .tera(.defaultVoice))
                    HStack(spacing: 10) {
                        Text("Скорость")
                        Slider(value: Binding(get: { vikVoiceSpeed }, set: {
                            VikVoice.speed = $0; vikVoiceSpeed = VikVoice.speed
                        }), in: VikVoice.speedRange, step: 0.05)
                        Text(String(format: "%.2f×", vikVoiceSpeed))
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                        if abs(vikVoiceSpeed - VikVoice.defaultSpeed) > 0.001 {
                            Button("Сбросить") {
                                VikVoice.speed = VikVoice.defaultSpeed
                                vikVoiceSpeed = VikVoice.speed
                            }
                            .controlSize(.small)
                        }
                    }
                    HStack(spacing: 10) {
                        Button("Проверить голос") { vik.previewVoice() }
                            .disabled(!vik.canPreviewVoice)
                        Button("Голоса macOS…") { openSystemVoiceSettings() }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                        if !vik.canPreviewVoice {
                            Text("Недоступно во время ответа или записи без наушников.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                role("Поведение и команды", note: "Без наушников микрофон выключается на время ответа, чтобы голос Алёны не попал в следующую заметку.") {
                    Toggle("Реагировать на обращение «Алёна»", isOn: Bindable(vik).enabled)
                    Toggle("Я в наушниках — не выключать микрофон", isOn: Bindable(vik).keepMicOpen)
                    Toggle("Записывать и реагировать только на мой голос", isOn: Binding(
                        get: { capture.ownerVoiceOnly },
                        set: { capture.setOwnerVoiceOnly($0) }
                    ))
                    let availability = capture.ownerVoiceAvailability
                    if let unavailable = availability.unavailableMessage {
                        Text(unavailable)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Чужая речь и фоновые разговоры не сохраняются в заметки и не вызывают Алёну. Проверка идёт локально по VoiceProfile/owner.json.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Stepper(value: Bindable(vik).pauseSeconds, in: 0...5, step: 0.5) {
                            Text("Пауза после вопроса: \(pauseLabel(vik.pauseSeconds))")
                        }
                        Text("Секунды тишины после вопроса, по которым Алёна начинает отвечать. 0 — ждать обычного завершения заметки.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 4)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Папка для Claude Code и Antigravity")
                            .font(.subheadline)
                        HStack {
                            TextField("Не задана", text: Bindable(vik).codeTaskFolder)
                                .textFieldStyle(.roundedBorder)
                            Button("Выбрать…") { chooseCodeTaskFolder() }
                            if !vik.codeTaskFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("Сбросить") { vik.codeTaskFolder = "" }
                            }
                        }
                        Text("«Задача для кода» и «идея» открывают Claude Code. «Задача для Antigravity» готовит поручение для agy. Выбери доверенную папку. После подтверждения агент сможет работать с её файлами.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 4)
                }

                if let catalogNote {
                    Text(catalogNote).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var modelsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                role("Секретарь", note: "Усилие, лимит расходов и размер пакета — в окне секретаря.") {
                    Picker("Агент", selection: Bindable(secretary).agent) {
                        ForEach(SecretaryAgent.allCases) { Text($0.displayName).tag($0) }
                    }
                    let options = secretary.agent.modelOptions(including: secretary.model)
                    if !options.isEmpty {
                        Picker("Модель", selection: Bindable(secretary).model) {
                            ForEach(options) { Text($0.displayName).tag($0.id) }
                        }
                    }
                    if secretary.agent == .claude {
                        ClaudeAuthField()
                    }
                }
                .disabled(secretary.isRunning)

                role("«Ангел и Демон»", note: "Только модели Gemini. Смена модели пересобирает досье «Ангела и Демона» при следующем открытии. Модель Алёны — на вкладке «Алёна».") {
                    ModelField(current: conversation,
                               options: StudioModelOptions.list(catalog: catalog, current: conversation,
                                                                defaults: [ModelSelection.defaultConversationModel]),
                               accepts: ModelSelection.isGeminiModel) { id in
                        if ModelSelection.setConversationModel(id) { conversation = ModelSelection.conversationModel }
                    }
                    Picker("Усилие «Ангела и Демона»", selection: Binding(get: { shouldersThinking }, set: {
                        ChatThinking.set($0, for: .shoulders); shouldersThinking = $0
                    })) {
                        ForEach(ChatThinking.allCases) { Text($0.title).tag($0) }
                    }
                    TTSVoicePicker("Голос Ангела", selection: Binding(get: { angelVoice }, set: {
                        UserDefaults.standard.set($0, forKey: ShoulderSpeaker.angelVoiceKey)
                        angelVoice = ShoulderSpeaker.angel.selectedVoiceID
                    }), defaultChoice: ShoulderSpeaker.angel.defaultVoiceChoice)
                    TTSVoicePicker("Голос Демона", selection: Binding(get: { demonVoice }, set: {
                        UserDefaults.standard.set($0, forKey: ShoulderSpeaker.demonVoiceKey)
                        demonVoice = ShoulderSpeaker.demon.selectedVoiceID
                    }), defaultChoice: ShoulderSpeaker.demon.defaultVoiceChoice)
                }

                role("Чтение документа", note: "Голос для чтения личного документа вслух в Studio. Тот же выбор доступен прямо в читалке.") {
                    TTSVoicePicker("Голос", selection: $readerVoice, includeAuto: true)
                }

                role("Анализ заметки", note: "Запускается после каждой записи. Gemini или id модели OpenRouter (с «/»).") {
                    ModelField(current: analysis,
                               options: StudioModelOptions.list(catalog: catalog, current: analysis,
                                                                defaults: [ModelSelection.defaultGeminiModel]),
                               accepts: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { id in
                        ModelSelection.setModel(id, for: .think)
                        analysis = ModelSelection.model(for: .think)
                    }
                }

                role("Облачная расшифровка", note: "Только по запросу. Расшифровка после записи остаётся на устройстве (Parakeet).") {
                    ModelField(current: cloud,
                               options: StudioModelOptions.list(catalog: catalog, current: cloud,
                                                                defaults: [ModelSelection.defaultGeminiModel]),
                               accepts: StudioModelOptions.isCloudTranscriber) { id in
                        ModelSelection.setModel(id, for: .hear)
                        cloud = Self.cloudModel()
                    }
                }

                if let catalogNote {
                    Text(catalogNote).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pauseLabel(_ seconds: Double) -> String {
        seconds <= 0 ? "выкл" : String(format: "%.1f с", seconds)
    }

    private func chooseCodeTaskFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Выбрать"
        let current = vik.codeTaskFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty { panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true) }
        if panel.runModal() == .OK, let url = panel.url {
            vik.codeTaskFolder = url.path
        }
    }

    private func openSystemVoiceSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent",
            "x-apple.systempreferences:com.apple.preference.universalaccess?SpeakableItems",
            "x-apple.systempreferences:com.apple.preference.universalaccess",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    private func syncFromDefaults() {
        let latestVikModel = ModelSelection.vikModel
        if vikModel != latestVikModel { vikModel = latestVikModel }
        let latestVikThinking = ChatThinking.current(for: .vik)
        if vikThinking != latestVikThinking { vikThinking = latestVikThinking }
        let latestVikVoice = VikVoice.selectedVoice
        if vikVoice != latestVikVoice { vikVoice = latestVikVoice }
        let latestVikSpeed = VikVoice.speed
        if abs(vikVoiceSpeed - latestVikSpeed) > 0.001 { vikVoiceSpeed = latestVikSpeed }
        let latestAngelVoice = ShoulderSpeaker.angel.selectedVoiceID
        if angelVoice != latestAngelVoice { angelVoice = latestAngelVoice }
        let latestDemonVoice = ShoulderSpeaker.demon.selectedVoiceID
        if demonVoice != latestDemonVoice { demonVoice = latestDemonVoice }
        let latestConversation = ModelSelection.conversationModel
        if conversation != latestConversation { conversation = latestConversation }
        let latestShouldersThinking = ChatThinking.current(for: .shoulders)
        if shouldersThinking != latestShouldersThinking { shouldersThinking = latestShouldersThinking }
    }

    private func role<Content: View>(_ title: String, note: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
            Text(note).font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func loadCatalog() async {
        // The catalog request carries only the key, but private mode means no cloud calls at all.
        guard !PrivateMode.isEnabled else {
            catalogNote = "Приватный режим: список моделей не загружается, id можно ввести вручную."
            return
        }
        do {
            catalog = StudioModelOptions.textModels(in: try await GeminiModelsAPI.fetch())
            StudioModelOptions.cachedCatalog = catalog
            catalogNote = nil
        } catch {
            catalogNote = "Список моделей Gemini не загружен (\(error.localizedDescription)). Id можно ввести вручную."
        }
    }
}

/// A picker over known ids plus a field for any other id. The typed id is
/// stored only on Return or «Применить», never per keystroke.
private struct ModelField: View {
    let current: String
    let options: [String]
    let accepts: (String) -> Bool
    let commit: (String) -> Void
    @State private var draft = ""

    var body: some View {
        Picker("Модель", selection: Binding(get: { current }, set: { commit($0) })) {
            ForEach(options, id: \.self) { Text($0).tag($0) }
        }
        HStack {
            TextField("Другая модель (id)", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(apply)
            Button("Применить", action: apply)
                .disabled(!accepts(draft))
        }
    }

    private func apply() {
        let id = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard accepts(id) else { return }
        commit(id)
        draft = ""
    }
}

/// The Anthropic API key Alyona's Claude model needs: one key, the same Keychain
/// entry the secretary uses in «API-ключ» mode. Saved only on «Сохранить» and never shown back.
private struct AnthropicKeyField: View {
    @State private var draft = ""
    @State private var source = AnthropicKey.source

    var body: some View {
        HStack {
            SecureField(source == nil ? "Ключ Anthropic" : "Новый ключ", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            Button("Сохранить", action: save)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        Text(source.map { "Ключ Anthropic: \($0). Он же используется секретарём в режиме «API-ключ»." }
             ?? "Ключа Anthropic нет: Алёна на Claude не ответит. Токен подписки (sk-ant-oat…) для API не подходит.")
            .font(.footnote)
            .foregroundStyle(source == nil ? .red : .secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func save() {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        APIKeySecureStore.write(key, for: AnthropicKey.keychainAccount)
        draft = ""
        source = AnthropicKey.source
    }
}

/// What pays for the Claude secretary: the CLI's claude.ai login or the
/// owner's key (Keychain, else `CLAUDE_KEY`). The key is saved only on
/// «Сохранить» and never shown back.
private struct ClaudeAuthField: View {
    @AppStorage(ClaudeAuth.defaultsKey) private var auth = ClaudeAuth.subscription
    @State private var draft = ""
    @State private var source = ClaudeAuth.keySource

    var body: some View {
        Picker("Оплата", selection: $auth) {
            ForEach(ClaudeAuth.allCases) { Text($0.displayName).tag($0) }
        }
        .pickerStyle(.segmented)
        if auth == .apiKey {
            HStack {
                SecureField(source == nil ? "Ключ Anthropic" : "Новый ключ", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("Сохранить", action: save)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text(source.map { "Оплата по токенам с баланса Anthropic Console, \($0)." }
                 ?? "Ключа нет: проход секретаря не запустится.")
                .font(.footnote)
                .foregroundStyle(source == nil ? .red : .secondary)
        }
    }

    private func save() {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        APIKeySecureStore.write(key, for: ClaudeAuth.keychainKey)
        draft = ""
        source = ClaudeAuth.keySource
    }
}

/// Manual cleanup only: nothing here runs on its own. Removes the heavy
/// working copies of old finished secretary runs (`SecretaryRunCleanup`).
private struct MaintenanceTab: View {
    let secretaryRunning: Bool

    @State private var plan: SecretaryRunCleanup.Plan?
    @State private var workspace: SecretaryWorkspace?
    @State private var loading = false
    @State private var confirming = false
    @State private var message: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Журналы проходов секретаря").font(.headline)
                if workspace == nil, !loading {
                    Text("Документ не открыт: папка проходов неизвестна.").foregroundStyle(.secondary)
                } else if let plan {
                    Text("Папка secretary/runs: \(Self.size(plan.totalBytes)).")
                    Text(plan.runIDs.isEmpty
                         ? "Чистить нечего."
                         : "Можно освободить \(Self.size(plan.bytes)) в \(plan.runIDs.count) старых проходах.")
                } else {
                    ProgressView().controlSize(.small)
                }
                HStack {
                    Button("Очистить…") { confirming = true }
                        .disabled(loading || secretaryRunning || (plan?.runIDs.isEmpty ?? true))
                    Button("Пересчитать") { Task { await reload() } }
                        .disabled(loading)
                }
                if secretaryRunning {
                    Text("Идёт проход секретаря — очистка подождёт.").font(.footnote).foregroundStyle(.secondary)
                }
                if let message {
                    Text(message).font(.footnote)
                }
                Text("Удаляются только рабочие копии законченных проходов: снимок реестра перед агентом и страницы пакета (export/, кроме manifest.json). Отчёты, ответы, run.json и резервные копии документа остаются. Последние \(SecretaryRunCleanup.defaultKeepLatest) проходов и незаконченные не трогаются.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await reload() }
        .confirmationDialog("Удалить рабочие копии старых проходов?", isPresented: $confirming) {
            Button("Удалить \(Self.size(plan?.bytes ?? 0))", role: .destructive) { Task { await clean() } }
        } message: {
            Text("\(plan?.runIDs.count ?? 0) проходов. Отменить нельзя.")
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        let found = PersonalDocumentLocation.current().flatMap(SecretaryWorkspace.init(document:))
        workspace = found
        guard let found else { plan = nil; return }
        plan = await Task.detached { SecretaryRunCleanup.plan(in: found) }.value
    }

    private func clean() async {
        guard let plan, let workspace else { return }
        loading = true
        let result = await Task.detached { () -> Result<Int64, Error> in
            Result { try SecretaryRunCleanup.apply(plan, in: workspace) }
        }.value
        loading = false
        switch result {
        case .success(let freed): message = "Освобождено \(Self.size(freed))."
        case .failure(let error): message = "Не удалось: \(error.localizedDescription)"
        }
        await reload()
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
