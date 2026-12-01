import SwiftUI
import WimmInfrastructure

/// How much the model may think before a conversation answers. Read on every
/// request, so a change applies to the next question or turn.
/// 2026-11-03 on `gemini-flash-latest`: none ≈ 2 s to the first line, low 2–6 s.
/// Raw values are stored in defaults and read by the web server
/// (`resolveDefaultThinking`), so they stay as they are.
enum ChatThinking: String, CaseIterable, Identifiable {
    case off, low, medium, model

    /// Each conversation keeps its own thinking level and model (`.vik` falls back
    /// to `ModelSelection.conversationModel` when unset).
    enum Role {
        case vik, shoulders

        var defaultsKey: String {
            switch self {
            case .vik: return "WimmStudio.vikThinking"
            case .shoulders: return "WimmStudio.shouldersThinking"
            }
        }

        /// Alyona keeps the level she had fixed before the setting existed.
        var fallback: ChatThinking {
            switch self {
            case .vik: return .low
            case .shoulders: return .off
            }
        }

        var currentModel: String {
            switch self {
            case .vik: return ModelSelection.vikModel
            case .shoulders: return ModelSelection.conversationModel
            }
        }

        @discardableResult
        func setModel(_ id: String) -> Bool {
            switch self {
            case .vik: return ModelSelection.setVikModel(id)
            case .shoulders: return ModelSelection.setConversationModel(id)
            }
        }
    }

    static func current(for role: Role) -> ChatThinking {
        UserDefaults.standard.string(forKey: role.defaultsKey).flatMap(Self.init(rawValue:)) ?? role.fallback
    }

    static func set(_ level: ChatThinking, for role: Role) {
        UserDefaults.standard.set(level.rawValue, forKey: role.defaultsKey)
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Без размышлений (быстрее всего)"
        case .low: return "Низкое"
        case .medium: return "Среднее"
        case .model: return "Высокое (как задумано моделью, медленнее всего)"
        }
    }

    var shortTitle: String {
        switch self {
        case .off: return "Без размышлений"
        case .low: return "Низкое"
        case .medium: return "Среднее"
        case .model: return "Высокое"
        }
    }

    /// The same levels for a Claude model (`ClaudeChatStream`).
    var claudeEffort: ClaudeChatStream.Effort {
        switch self {
        case .off: return .least
        case .low: return .low
        case .medium: return .medium
        case .model: return .modelDefault
        }
    }

    /// nil asks for the least thinking the model accepts.
    var config: GeminiChatStream.Thinking? {
        switch self {
        case .off: return nil
        case .low: return .lowLevel
        case .medium: return .mediumLevel
        case .model: return .modelDefault
        }
    }
}

/// Human names for Gemini and Claude ids in a chat-style picker. Pure, so it is testable.
enum ChatModelName {
    /// `gemini-3.8-flash` → «Gemini 3.8 Flash», `gemini-flash-latest` → «Gemini Flash (последняя)»,
    /// `claude-sonnet-5-5` → «Claude Sonnet 5.5».
    static func display(_ id: String) -> String {
        var parts = id.split(separator: "-").map(String.init)
        if parts.first?.lowercased() == "claude" {
            let words = parts.filter { !$0.allSatisfy(\.isNumber) }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
            // Version digits only; a dated snapshot suffix (20251001) is not a version.
            let version = parts.filter { $0.allSatisfy(\.isNumber) && $0.count <= 2 }.joined(separator: ".")
            return (words + (version.isEmpty ? [] : [version])).joined(separator: " ")
        }
        guard parts.first?.lowercased() == "gemini" else { return id }
        var suffix = ""
        if parts.last?.lowercased() == "latest" { parts.removeLast(); suffix = " (последняя)" }
        else if parts.last?.lowercased() == "preview" { parts.removeLast(); suffix = " (preview)" }
        let words = parts.map { word -> String in
            word.first.map { $0.isNumber } == true ? word : word.prefix(1).uppercased() + word.dropFirst()
        }
        return words.joined(separator: " ") + suffix
    }

    /// The short list a chat picker shows first: the current model, the
    /// built-in default and Google's moving aliases (always callable).
    /// `claude` adds Anthropic's models: only Alyona can speak through them.
    static func quickList(current: String, claude: Bool = false) -> [String] {
        StudioModelOptions.list(catalog: ["gemini-flash-latest", "gemini-pro-latest", "gemini-flash-lite-latest"]
                                    + (claude ? ModelSelection.claudeConversationModels : []),
                                current: current,
                                defaults: [ModelSelection.defaultConversationModel])
    }
}

/// A chat-app model chip («Gemini 3.8 Flash · Низкое ⌄»): models with a check,
/// an «Усилие» submenu, the rest of the catalog under «Другие модели».
struct ChatModelMenu: View {
    let role: ChatThinking.Role
    let openModelsWindow: @MainActor () -> Void

    @State private var model: String
    @State private var thinking: ChatThinking
    @State private var catalog = StudioModelOptions.cachedCatalog

    init(role: ChatThinking.Role, openModelsWindow: @escaping @MainActor () -> Void) {
        self.role = role
        self.openModelsWindow = openModelsWindow
        _model = State(initialValue: role.currentModel)
        _thinking = State(initialValue: ChatThinking.current(for: role))
    }

    var body: some View {
        Menu {
            Section("Модель") {
                Picker("Модель", selection: modelBinding) {
                    ForEach(quick, id: \.self) { Text(ChatModelName.display($0)).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Divider()
            Picker("Усилие: \(thinking.shortTitle)", selection: thinkingBinding) {
                ForEach(ChatThinking.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            if !more.isEmpty {
                Menu("Другие модели") {
                    ForEach(more, id: \.self) { id in
                        Button(ChatModelName.display(id)) { choose(id) }
                    }
                }
            }
            Divider()
            Button(role == .vik ? "Настройки Алёны…" : "Настройки…", action: openModelsWindow)
        } label: {
            Text("\(ChatModelName.display(model)) · \(thinking.shortTitle)")
                .font(.system(size: 11, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Модель и усилие для ответа.")
        .onAppear(perform: syncFromDefaults)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            syncFromDefaults()
        }
        .task { await loadCatalog() }
    }

    private func syncFromDefaults() {
        let latestModel = role.currentModel
        if model != latestModel { model = latestModel }
        let latestThinking = ChatThinking.current(for: role)
        if thinking != latestThinking { thinking = latestThinking }
    }

    private var quick: [String] { ChatModelName.quickList(current: model, claude: role == .vik) }

    private var more: [String] {
        let shown = Set(quick)
        return catalog.filter { !shown.contains($0) }
    }

    private var modelBinding: Binding<String> {
        Binding(get: { model }, set: { choose($0) })
    }

    private var thinkingBinding: Binding<ChatThinking> {
        Binding(get: { thinking }, set: { level in
            ChatThinking.set(level, for: role)
            thinking = level
        })
    }

    private func choose(_ id: String) {
        if role.setModel(id) { model = role.currentModel }
    }

    /// The catalog request carries only the key, but private mode means no cloud calls at all.
    private func loadCatalog() async {
        guard catalog.isEmpty, !PrivateMode.isEnabled else { return }
        guard let fetched = try? await GeminiModelsAPI.fetch() else { return }
        let ids = StudioModelOptions.textModels(in: fetched)
        StudioModelOptions.cachedCatalog = ids
        catalog = ids
    }
}
