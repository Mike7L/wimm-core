#if os(iOS)
import AVFoundation
import Combine
import Speech
import SwiftUI
import WimmDomain
import WimmInfrastructure

/// A live voice conversation in the foreground, like the tablet Алёна: the
/// microphone stays open while the panel is, she answers when the user pauses,
/// and he can cut her off by speaking. Never an ambient listener: it starts by
/// the button and ends with the panel, the background, a call or a Wimm recording.
@MainActor
struct IOSAlenaView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var appState: AppState
    @StateObject private var alena = IOSAlenaSession()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if alena.active {
                        Label(alena.status, systemImage: alena.statusImage)
                            .font(.headline)
                        if !alena.partial.isEmpty {
                            Text(alena.partial).foregroundStyle(.secondary)
                        }
                        if alena.phase == .speaking || alena.phase == .thinking {
                            Button("Стоп", systemImage: "stop.fill") { alena.stop() }
                        }
                        Button("Закончить разговор", systemImage: "phone.down", role: .destructive) {
                            alena.end()
                        }
                    } else {
                        Button {
                            alena.begin { !appState.audioRecorder.isRecording && !appState.showCapture }
                        } label: {
                            Label("Поговорить с Алёной", systemImage: "waveform")
                                .font(.headline)
                        }
                        .disabled(alena.preparing || appState.audioRecorder.isRecording)
                    }
                    if let notice = alena.notice { Text(notice).font(.footnote) }
                } footer: {
                    Text("Алёна ищет ответ в заметках и личном документе Wimm. Пока идёт разговор, микрофон открыт; речь распознаётся на iPhone, вопрос и найденное уходят выбранной в Wimm модели. Перебить можно голосом. Разговор не сохраняется.")
                }
                if !alena.lines.isEmpty {
                    Section {
                        ForEach(alena.lines) { line in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(line.fromUser ? "Ты" : "Алёна").font(.caption).foregroundStyle(.secondary)
                                Text(line.text).textSelection(.enabled)
                            }
                        }
                    }
                }
                Section {
                    TextField("Или напиши вопрос", text: $alena.typed, axis: .vertical)
                        .lineLimit(1...4)
                    Button("Спросить", systemImage: "arrow.up.circle") { alena.askTyped() }
                        .disabled(alena.phase == .thinking || appState.audioRecorder.isRecording
                                  || alena.typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("Алёна")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
        }
        .onAppear { appState.audioRecorder.beforeStart = { [weak alena] in alena?.clear() } }
        .onDisappear { alena.clear(); appState.audioRecorder.beforeStart = nil }
        .onChange(of: scenePhase) { _, phase in if phase == .background { alena.clear() } }
        .onReceive(appState.audioRecorder.$isRecording) { active in if active { alena.clear() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { event in
            if (event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                == AVAudioSession.InterruptionType.began.rawValue { alena.clear() }
        }
    }
}

@MainActor
final class IOSAlenaSession: ObservableObject {
    enum Phase { case listening, thinking, speaking }

    struct Line: Identifiable {
        let id = UUID()
        let fromUser: Bool
        var text: String
    }

    @Published var typed = ""
    @Published private(set) var active = false
    @Published private(set) var preparing = false
    @Published private(set) var phase: Phase = .listening
    @Published private(set) var partial = ""
    @Published private(set) var lines: [Line] = []
    @Published private(set) var notice: String?

    var status: String {
        switch phase {
        case .listening: "Слушаю"
        case .thinking: "Ищу и думаю…"
        case .speaking: "Говорю — можно перебить"
        }
    }

    var statusImage: String {
        switch phase {
        case .listening: "mic"
        case .thinking: "magnifyingglass"
        case .speaking: "speaker.wave.2"
        }
    }

    /// The end of the user's turn: this long without a new word (the tablet Алёна's value).
    private static let turnPause: Duration = .milliseconds(1250)
    /// Her own voice can still come back from the room this long after she stops.
    private static let echoGuard: TimeInterval = 1.2
    /// The conversation ends after this much silence.
    private static let idleLimit: TimeInterval = 45

    private let words = AlenaWords(core: RustCore.shared, surface: .phone)
    private let io = AlenaVoiceIO()
    private var recognizer: SFSpeechRecognizer?
    private var recognition: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var listenID = UUID()
    /// Words at the start of this recognition that were her own voice.
    private var echoWords = 0
    /// What the user has said in this recognition, echo removed.
    private var heard = ""
    /// A question whose answer the user talked over before it came: his next words continue it.
    private var pending = ""
    private var pause: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var lastActivity = Date()
    private var echoUntil = Date.distantPast
    private var spokenReply: String?
    private var interruption: String?
    /// What was said in this conversation; kept nowhere but in the core's memory.
    private var talk: AlenaTalk?
    private var turn: Task<Void, Never>?
    private var token: TurnToken?
    private var startID = UUID()

    // MARK: Conversation

    func begin(mayStart: @escaping @MainActor () -> Bool) {
        guard !active, !preparing, mayStart() else { return }
        guard !PrivateMode.isEnabled else { notice = "Алёна недоступна в приватном режиме."; return }
        let id = UUID()
        startID = id
        preparing = true
        notice = nil
        Task { [weak self] in
            guard let self else { return }
            defer { if startID == id { preparing = false } }
            let speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard startID == id, mayStart() else { return }
            guard speech == .authorized else { notice = "Распознавание речи не разрешено. Можно написать вопрос."; return }
            let mic = await AVAudioApplication.requestRecordPermission()
            guard startID == id, mayStart(), !PrivateMode.isEnabled else { return }
            guard mic else { notice = "Микрофон не разрешён. Можно написать вопрос."; return }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU")),
                  recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
                notice = "Распознавание русского на iPhone сейчас недоступно. Можно написать вопрос."; return
            }
            do {
                io.onFailure = { [weak self] in self?.end(notice: "Звук прервался. Можно начать снова.") }
                try io.start()
            } catch {
                notice = "Не удалось открыть микрофон. Можно написать вопрос."; return
            }
            self.recognizer = recognizer
            active = true
            phase = .listening
            lastActivity = Date()
            if !io.echoCancelling {
                notice = "Эхоподавление недоступно: пока Алёна говорит, перебить можно только кнопкой «Стоп»."
            }
            log("[IOSAlena] conversation_started")
            listen()
            watchdog = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self?.checkIdle()
                }
            }
        }
    }

    /// Ends the conversation; the lines stay on screen until the panel closes.
    func end(notice: String? = nil) {
        startID = UUID()
        cancelTurn()
        stopListening()
        watchdog?.cancel()
        watchdog = nil
        io.stop()
        spokenReply = nil
        phase = .listening
        active = false
        preparing = false
        partial = ""
        pending = ""
        self.notice = notice
    }

    /// Stops her answer or her search; the conversation goes on.
    func stop() {
        cancelTurn()
        if let heardPart = io.stopSpeaking() { interrupted(heard: heardPart) }
        spokenReply = nil
        phase = .listening
        lastActivity = Date()
    }

    func clear() {
        end()
        talk = nil
        lines = []
        interruption = nil
        typed = ""
        notice = nil
    }

    func askTyped() {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.utf8.count <= 8_000 else { notice = "Вопрос слишком длинный для одного запроса."; return }
        typed = ""
        stop()
        ask((try? words.typed(text)) ?? text)
    }

    private func checkIdle() {
        guard active, phase == .listening, heard.isEmpty, pending.isEmpty, !io.isSpeaking else { return }
        if Date().timeIntervalSince(lastActivity) > Self.idleLimit {
            log("[IOSAlena] conversation_idle_end")
            end(notice: "Разговор закончен: долго было тихо.")
        }
    }

    // MARK: Listening

    private func listen() {
        guard active, let recognizer else { return }
        stopListening()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.contextualStrings = ["Алёна", "Wimm"]
        self.request = request
        io.sink.set(request)
        let id = UUID()
        listenID = id
        echoWords = 0
        heard = ""
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = (result?.isFinal ?? false) || error != nil
            Task { @MainActor in self?.recognized(text, final: final, id: id) }
        }
    }

    private func stopListening() {
        listenID = UUID()
        pause?.cancel()
        pause = nil
        io.sink.set(nil)
        request?.endAudio()
        request = nil
        recognition?.cancel()
        recognition = nil
        heard = ""
    }

    private func recognized(_ text: String?, final: Bool, id: UUID) {
        guard id == listenID, active else { return }
        if let text {
            guard let said = try? words.bargeIn(text, reply: spokenReply ?? "", skipping: echoWords) else {
                end(notice: "Не удалось разобрать речь. Можно начать снова.")
                return
            }
            var own = said.own
            let echo = io.isSpeaking || Date() < echoUntil
            if echo, heard.isEmpty, !own.isEmpty {
                if said.is {
                    stop()
                } else {
                    echoWords = said.words
                    own = ""
                }
            }
            if !own.isEmpty, own != heard {
                if phase == .thinking { talkedOver() }
                heard = own
                partial = pending.isEmpty ? own : pending + " " + own
                lastActivity = Date()
                pause?.cancel()
                pause = Task { [weak self] in
                    do { try await Task.sleep(for: Self.turnPause) } catch { return }
                    self?.commit(id: id)
                }
            }
        }
        if final {
            if !heard.isEmpty { commit(id: id) }
            else {
                // The task ended with nothing said (its time limit, an error): listen again.
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    guard let self, listenID == id, active else { return }
                    listen()
                }
            }
        }
    }

    /// The user paused: his words so far are the question.
    private func commit(id: UUID) {
        guard id == listenID, active, !heard.isEmpty else { return }
        let text = (pending.isEmpty ? heard : pending + " " + heard).trimmingCharacters(in: .whitespacesAndNewlines)
        partial = ""
        listen()
        if (try? words.isStop(text)) == true {
            pending = ""
            return
        }
        pending = text
        ask(text)
    }

    /// He spoke again before her answer came: drop the answer, keep his words.
    private func talkedOver() {
        cancelTurn()
        if let last = lines.last, last.fromUser { lines.removeLast() }
        phase = .listening
    }

    private func interrupted(heard part: String) {
        interruption = part
        log(part.isEmpty ? "[IOSAlena] Перебил до начала ответа" : "[IOSAlena] Перебил; услышано символов: \(part.count)")
        if let index = lines.lastIndex(where: { !$0.fromUser }) {
            lines[index].text = part.isEmpty ? "…" : part + " …"
        }
    }

    // MARK: Answering

    private func cancelTurn() {
        token?.end()
        token = nil
        turn?.cancel()
        turn = nil
        if phase == .thinking { phase = .listening }
    }

    private func ask(_ query: String) {
        guard !PrivateMode.isEnabled else { end(notice: "Алёна недоступна в приватном режиме."); return }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        cancelTurn()
        let heardBefore = interruption
        interruption = nil
        lines.append(Line(fromUser: true, text: query))
        phase = .thinking
        notice = nil
        let token = TurnToken()
        self.token = token
        turn = Task { [weak self] in
            let reply: (text: String, aloud: String)
            do {
                guard let question = try self?.question(query, interrupted: heardBefore) else { return }
                reply = try await Self.answer(question, token: token)
            } catch {
                guard let self, token.alive, !Task.isCancelled else { return }
                cancelTurn()
                pending = ""
                if PrivateMode.isEnabled { end(notice: "Алёна недоступна в приватном режиме."); return }
                log("[IOSAlena] reply_failed \(error.localizedDescription)")
                notice = (error as? AlenaRefusal)?.errorDescription
                    ?? "Не удалось получить ответ. Проверь подключение и ключ модели в настройках Wimm."
                return
            }
            guard let self, token.alive, !Task.isCancelled else { return }
            guard !PrivateMode.isEnabled else { end(notice: "Алёна недоступна в приватном режиме."); return }
            token.end()
            self.token = nil
            pending = ""
            lines.append(Line(fromUser: false, text: (try? words.withoutCitations(reply.text)) ?? reply.text))
            speak(reply.aloud)
        }
    }

    private func question(_ query: String, interrupted: String?) throws -> AlenaQuestion {
        if talk == nil, let core = RustCore.shared { talk = try AlenaTalk(core: core) }
        return AlenaQuestion(query, input: .live, talk: talk, interrupted: interrupted)
    }

    private func speak(_ text: String) {
        guard active else {
            // A typed question outside a conversation: the answer stays on screen.
            phase = .listening
            return
        }
        spokenReply = text
        phase = .speaking
        io.speak(text) { [weak self] in
            guard let self else { return }
            spokenReply = nil
            phase = .listening
            echoUntil = Date().addingTimeInterval(Self.echoGuard)
            lastActivity = Date()
        }
    }

    /// One answer, for the screen and for the voice.
    nonisolated private static func answer(_ question: AlenaQuestion, token: TurnToken) async throws -> (text: String, aloud: String) {
        try PrivateMode.checkCloudEgress(provider: "Alena")
        defer { IOSRustSearch.notes?.used() }
        let reader = try IOSRustSearch.reader()
        guard token.hold(reader) else { throw CancellationError() }
        var text = "", sentences: [String] = []
        let events = AlenaExchange(reader: reader, model: ModelSelection.vikModel, origin: "IOSAlena")
            .stream(question, mayGoOn: { token.alive })
        for try await event in events {
            switch event {
            case .text(let piece): text += piece
            case .say(let sentence): sentences.append(sentence)
            default: break
            }
        }
        // A stream whose reading task was cancelled ends without an error.
        try Task.checkCancellation()
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), sentences.joined(separator: " "))
    }
}

/// Lets the exchange see that the turn was dropped, and closes its reader with it.
private final class TurnToken: @unchecked Sendable {
    private let lock = NSLock()
    private var isAlive = true
    private var reader: AlenaReader?
    var alive: Bool { lock.withLock { isAlive } }

    /// False when the turn is over already.
    func hold(_ reader: AlenaReader) -> Bool {
        lock.withLock {
            if isAlive { self.reader = reader }
            return isAlive
        }
    }

    /// Closes off the main thread: the notes of a whole library may be freed with the reader.
    func end() {
        let held = lock.withLock {
            defer { reader = nil }
            isAlive = false
            return reader
        }
        if let held { Task.detached(priority: .userInitiated) { held.close() } }
    }
}
#endif
