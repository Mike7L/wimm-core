import SwiftUI
import UserNotifications
import WimmInfrastructure

@MainActor
final class PhoneRelayState: ObservableObject {
    static let shared = PhoneRelayState()
    @Published var token = "" {
        didSet { if token != oldValue { register() } }
    }
    @Published private(set) var registration = "Ожидаю токен APNs…"
    private var registrationTask: Task<Void, Never>?

    func register() {
        registrationTask?.cancel()
        guard !PrivateMode.isEnabled, let relay = PhoneRelay.current(), !token.isEmpty else { return }
        registration = "Подключаю iPhone…"
        registrationTask = Task {
            let session = URLSession(configuration: .ephemeral, delegate: RelayNoRedirect(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            do {
                var request = URLRequest(url: relay.endpoint.appendingPathComponent("device/token"), timeoutInterval: 8)
                request.httpMethod = "POST"
                request.setValue("Bearer " + relay.secret, forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                #if DEBUG
                let environment = "sandbox"
                #else
                let environment = "production"
                #endif
                request.httpBody = try JSONEncoder().encode(["token": token, "environment": environment])
                try Task.checkCancellation()
                guard PhoneRelay.current() == relay else { return }
                try PrivateMode.checkCloudEgress(provider: "Wimm MCP")
                let (_, response) = try await session.bytes(for: request)
                guard !Task.isCancelled, PhoneRelay.current() == relay else { return }
                switch (response as? HTTPURLResponse)?.statusCode {
                case 204: registration = "iPhone подключён"
                case 401: registration = "Проверьте секрет устройства"
                case 400: registration = "Проверьте среду APNs и токен"
                default: registration = "Шлюз не принял регистрацию"
                }
            } catch {
                if !Task.isCancelled { registration = "Не удалось подключить iPhone" }
            }
        }
    }

    func disconnect() {
        registrationTask?.cancel()
        refresh?.cancel()
        again = false
        endPreparationTime()
        status = ""
        PhoneRelay.disable()
        registration = "Ожидаю токен APNs…"
    }
    @Published private(set) var status = ""
    private var refresh: Task<Void, Never>?
    private var again = false
    private var preparationTime: UIBackgroundTaskIdentifier = .invalid

    private func endPreparationTime() {
        guard preparationTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(preparationTime)
        preparationTime = .invalid
    }

    func update() {
        guard !PrivateMode.isEnabled, let relay = PhoneRelay.current(), !relay.fixture,
              UIApplication.shared.applicationState == .active else { return }
        guard refresh == nil else { again = true; return }
        let file = VoiceNoteSearch.directory.appendingPathComponent(LibraryRecallSource.cacheFileName)
        if FileManager.default.fileExists(atPath: file.path) {
            status = "Обновляю снимок библиотеки…"
        } else {
            status = "Готовлю первый снимок. Оставьте Wimm открытым до появления даты снимка."
            // Switching straight to a call otherwise suspends the first build.
            preparationTime = UIApplication.shared.beginBackgroundTask(withName: "Wimm initial search snapshot") {
                [weak self] in
                MainActor.assumeIsolated { self?.endPreparationTime() }
            }
        }
        refresh = Task(priority: .utility) {
            defer {
                endPreparationTime()
                refresh = nil
                if again { again = false; update() }
            }
            do {
                try Task.checkCancellation()
                var directory = VoiceNoteSearch.directory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try directory.setResourceValues(values)
                let source = LibraryRecallSource(includeFingerprints: true, cacheDirectory: directory)
                try await source.publishForVoiceSearch()
                guard !Task.isCancelled, PhoneRelay.current() == relay else { return }
                let docCache = PersonalDocumentSnapshotCache()
                docCache.ensureReadableAfterFirstUnlock()
                let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
                guard attrs[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication,
                      let date = attrs[.modificationDate] as? Date else { throw URLError(.cannotOpenFile) }
                let docLabel = docCache.exists ? "заметки и документ" : "заметки; документ ещё не загружен"
                status = "Снимок готов (\(docLabel)). " + date.formatted(date: .abbreviated, time: .shortened)
            } catch {
                if !Task.isCancelled {
                    status = "Не удалось подготовить снимок. Нажмите «Обновить поиск» и оставьте Wimm открытым."
                }
            }
        }
    }
}

struct PhoneRelaySettings: View {
    @ObservedObject private var state = PhoneRelayState.shared
    @EnvironmentObject private var app: AppState
    @State private var active = PhoneRelay.current()
    @State private var address = "https://wimm-phone-relay-232893217951.europe-west3.run.app"
    @State private var secret = ""
    @State private var fixture = true
    @State private var error = ""
    @State private var activation: Task<Void, Never>?
    @State private var canCreate = PhoneRelay.canCreate
    @State private var canDraftTasks = PhoneRelay.canDraftTasks

    var body: some View {
        Form {
            if let active {
                Section {
                    Text(active.endpoint.absoluteString)
                    Text(active.fixture ? "Только тестовая заметка" : "Поиск по заметкам iPhone")
                    if !active.fixture {
                        Text(state.status.isEmpty ? "Снимок ещё не проверен" : state.status)
                            .onAppear {
                                if state.status.isEmpty && !app.audioRecorder.isRecording { state.update() }
                            }
                        Button("Обновить поиск") { state.update() }.disabled(app.audioRecorder.isRecording)
                    }
                    Button("Выключить", role: .destructive) {
                        state.disconnect()
                        self.active = nil
                        secret = ""
                        fixture = true
                        canCreate = false
                        canDraftTasks = false
                    }
                }
                Section {
                    Toggle("Разрешить удалённое сохранение", isOn: $canCreate)
                        .onChange(of: canCreate) { _, allowed in PhoneRelay.canCreate = allowed }
                } footer: {
                    Text(active.fixture
                        ? "Тестовая заметка сохраняется вне библиотеки и не синхронизируется."
                        : "Подключённый помощник сможет по вашей просьбе сохранять новые текстовые заметки в библиотеку. Существующие заметки он не изменяет. О каждой сохранённой заметке приходит уведомление. iPhone сразу отправляет заметку в iCloud; если в уведомлении написано «откройте Wimm», отправка не удалась: откройте Wimm.")
                }
                Section {
                    Toggle("Разрешить черновики поручений", isOn: $canDraftTasks)
                        .onChange(of: canDraftTasks) { _, allowed in PhoneRelay.canDraftTasks = allowed }
                } footer: {
                    Text(active.fixture
                        ? "Тестовый черновик сохраняется вне библиотеки и никуда не отправляется."
                        : "Подключённый помощник сможет по вашей просьбе сохранить черновик поручения как заметку. Он ничего не запускает: поручение стартует только кнопкой «Запустить» в Wimm Studio на Mac, в течение 24 часов. О каждом черновике приходит уведомление. iPhone сразу отправляет черновик в iCloud; если в уведомлении написано «откройте Wimm», отправка не удалась: откройте Wimm.")
                }
                Section {
                    Text(PrivateMode.isEnabled ? "Поиск закрыт в приватном режиме" : state.registration)
                    Button("Подключить повторно") {
                        UIApplication.shared.registerForRemoteNotifications()
                        state.register()
                    }.disabled(PrivateMode.isEnabled)
                } footer: {
                    Text("Шлюз хранит токен APNs в памяти. Если он перезапустился, откройте Wimm перед звонком.")
                }
            } else {
                Section {
                    TextField("https://…run.app", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Секрет устройства", text: $secret)
                    Toggle("Только тестовая заметка", isOn: $fixture)
                } footer: {
                    Text(fixture ? "Тест возвращает выдуманную заметку без доступа к библиотеке." :
                        "Шлюз и подключённый помощник смогут читать фрагменты заметок и личного документа без подтверждения каждого запроса. Подключайте только свой защищённый шлюз.")
                }
                Button("Включить поиск") {
                    activation = Task {
                        defer { activation = nil }
                        await enable()
                    }
                }.disabled(activation != nil || app.audioRecorder.isRecording || PrivateMode.isEnabled)
                if !error.isEmpty { Text(error) }
            }
        }
        .navigationTitle("Удалённый поиск (MCP)")
        .onDisappear { activation?.cancel() }
    }

    private func enable() async {
        guard let url = URL(string: address) else { error = "Проверьте адрес шлюза"; return }
        do {
            guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) else {
                error = "Разрешите уведомления Wimm в настройках iOS"
                return
            }
            guard !Task.isCancelled, !PrivateMode.isEnabled, !app.audioRecorder.isRecording else { return }
            let relay = PhoneRelay(endpoint: url, secret: secret, fixture: fixture)
            try relay.enable()
            active = relay
            secret = ""
            error = ""
            UIApplication.shared.registerForRemoteNotifications()
            state.register()
            state.update()
        } catch { self.error = "Проверьте адрес HTTPS без /mcp и секрет устройства (от 32 символов)." }
    }
}
