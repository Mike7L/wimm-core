import AppKit
import Foundation
import Observation
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure
import WimmSecretary

@MainActor
protocol VikCapturing: AnyObject {
    var isRecording: Bool { get }
    var isBusy: Bool { get }
    var isSending: Bool { get }
    var recordingURL: URL? { get }
    var actionRevision: UInt64 { get }
    var liveText: String { get }
    var isSpeech: Bool { get }
    var ownerVoiceOnly: Bool { get }
    var ownerMatchedFile: URL? { get }
    var quietAfterSpeech: (seconds: Double, revision: UInt64)? { get }
    /// The current note was opened by the name while recording was off.
    var openedByWake: Bool { get }
    /// Nil closes the standby microphone; safe to repeat.
    func setWakeStandby(_ matcher: (@MainActor (String) -> Bool)?)
    func start(ifUnchangedSince revision: UInt64) async
    /// One note, then recording is off again (`CaptureSession.startSingleNote`).
    func startSingleNote() async
    func send() async
    @discardableResult
    func stop(ifUnchangedSince revision: UInt64, recordingURL: URL, silenceRevision: UInt64?) async -> Bool
}

extension CaptureSession: VikCapturing {}

/// One exchange. An explicit capture command revokes its lease synchronously;
/// callbacks and delayed tasks can never acquire authority over a newer note.
@MainActor @Observable
final class VikAssistant {
    enum Phase: Equatable { case idle, listening, finishing, thinking, speaking, failed }
    typealias ReplyStream = (_ query: String, _ note: String, _ tools: [GeminiChatStream.Tool]) -> AsyncThrowingStream<String, Error>

    let tasks: VikTasks
    @ObservationIgnored private var isTaskReply = false
    private(set) var phase: Phase = .idle
    private(set) var request = ""
    private(set) var answer = ""
    /// The reply sentence the voice is reading now; the banner follows it.
    private(set) var nowSpeaking = ""
    /// The word of the reply in the air, with its neighbours; the banner shows these
    /// three instead of the whole sentence. Nil until the voice reports a word.
    private(set) var spokenWords: VikSpokenWords.Window?
    private(set) var errorMessage: String?
    private(set) var savedReply: URL?
    /// The current exchange was typed in the panel: no note, no capture lease.
    private(set) var isTextExchange = false
    /// The open question «запустить секретаря?»; a button or a short spoken yes/no answers it.
    private(set) var secretaryOffer: VikSecretaryOffer?
    /// «Работаем вместе» (`VikWorkSession`): the task the user is on; nil when none is running.
    private(set) var workSession: VikWorkSession?
    @ObservationIgnored private var workPace = VikWorkPace(lastHeard: .distantPast)
    @ObservationIgnored private var workLiveText = ""
    /// The current exchange is a work session's check-in: nobody asked, she may say nothing.
    @ObservationIgnored private var isCheckIn = false
    @ObservationIgnored private var checkInQuiet: TimeInterval = 0
    /// The clock of the work session and of the answer window; tests move it.
    @ObservationIgnored var workClock: () -> Date = { Date() }
    /// Her last reply asked the user something: until `until`, the next note in which he
    /// speaks is his answer and needs no name (user's decision 2026-12-03). `heardFile` and
    /// `heardText` are what an open microphone had already heard before she finished.
    private(set) var answerWait: AnswerWait?
    struct AnswerWait: Equatable { let until: Date; let heardFile: URL?; let heardText: String }
    /// How long after her question a note still counts as the answer.
    static let answerWindow: TimeInterval = 120
    /// Quiet that sends an answer: longer than after a question by name, he is telling, not asking.
    static let answerPauseSeconds = 3.0
    /// The note taken as an answer; it waits `answerPauseSeconds`, not `pauseSeconds`.
    @ObservationIgnored private var answerFile: URL?
    @ObservationIgnored private var interruption: URL?
    @ObservationIgnored private var listeningCue = ListeningCue()

    /// Only acknowledge fresh dictation at a speech break. Never send text for a cue.
    private struct ListeningCue {
        var next = Date.distantFuture
        var lastSize = 0
        var speechEnded: Date?
        var heardSpeech = false
        var playing = false
        var alternate = false
    }

    private func listenAlong(_ text: String) {
        guard keepMicOpen, !text.isEmpty else { return }
        let now = workClock()
        if capture.isSpeech {
            if listeningCue.playing { voice.stop(); listeningCue.playing = false }
            listeningCue.heardSpeech = true
            listeningCue.speechEnded = nil
            return
        }
        guard listeningCue.heardSpeech else { return }
        if listeningCue.speechEnded == nil { listeningCue.speechEnded = now }
        guard let end = listeningCue.speechEnded, now.timeIntervalSince(end) >= 0.25 else { return }
        listeningCue.heardSpeech = false
        guard now >= listeningCue.next, text.count >= listeningCue.lastSize + 50,
              pauseSeconds == 0 || pauseSeconds >= 1.2 else { return }
        listeningCue.next = now.addingTimeInterval(25)
        listeningCue.lastSize = text.count
        listeningCue.playing = true
        voice.enqueue(listeningCue.alternate ? "Слушаю." : "Угу.")
        listeningCue.alternate.toggle()
        log("[Vik] listening_cue")
    }

    /// A direct offer can invite a reply even when the model omitted the question mark.
    nonisolated static func asksTheUser(_ answer: String) -> Bool {
        let spoken = withoutCitations(answer)
        return spoken.contains("?") || spoken.range(
            of: #"(?:^|[.!?]\s+)(?:Если хочешь,\s+(?:я\s+)?(?:могу|соберу|покажу|найду|расскажу|проверю|помогу)\b|Если скажешь\s+«[^»]+»,\s+я\b)"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }
    /// What a button press did («Запускаю секретаря.», a refusal); the host shows it as a receipt.
    @ObservationIgnored var onNotice: ((String) -> Void)?
    @ObservationIgnored private var offerSpoken = false
    @ObservationIgnored private var offerExpiry: Task<Void, Never>?
    var enabled = true {
        didSet {
            preferences?.set(enabled, forKey: "WimmStudio.vikEnabled")
            if !enabled { tasks.suspend(); cancel(reason: "disabled") }
            else if monitor != nil, !isPrivate() { voice.prepare() }
        }
    }

    /// Headphones mode: Vik never closes the microphone. The note with the
    /// address rolls over like any other; the reply is bound to that closed
    /// file, and capture goes on in the next note. Without headphones the
    /// next note would record Vik's own voice.
    var keepMicOpen = false {
        didSet {
            guard keepMicOpen != oldValue else { return }
            preferences?.set(keepMicOpen, forKey: Self.keepMicOpenKey)
            cancel(reason: "mic_mode_changed")
        }
    }
    static let keepMicOpenKey = "WimmStudio.vikKeepMicOpen"

    /// The name is heard with recording off too: the microphone stays open in memory
    /// (`CaptureSession.setWakeStandby`), nothing is saved until «Алёна» opens a note.
    /// Off by default: it keeps the microphone on whenever Studio runs.
    var listensWithoutRecording = false {
        didSet {
            guard listensWithoutRecording != oldValue else { return }
            preferences?.set(listensWithoutRecording, forKey: Self.listensWithoutRecordingKey)
            updateWakeStandby()
        }
    }
    static let listensWithoutRecordingKey = "WimmStudio.vikListensWithoutRecording"

    /// Without headphones the standby would hear her own reply, so it is closed while she answers.
    private var wantsWakeStandby: Bool {
        enabled && listensWithoutRecording && !isPrivate() && (keepMicOpen || !isResponding)
    }

    private func updateWakeStandby() {
        guard wantsWakeStandby else { capture.setWakeStandby(nil); return }
        capture.setWakeStandby { text in VikRequest.extract(from: text) != nil }
    }
    /// Quiet after a spoken question that sends it to Vik; 0 leaves only the
    /// ordinary note split. Read from the microphone level, not from live-text stability.
    static let pauseKey = "WimmStudio.vikPauseSeconds"
    static let defaultPauseSeconds = 1.5
    var pauseSeconds: Double = defaultPauseSeconds {
        didSet {
            let clamped = max(0, pauseSeconds)
            if pauseSeconds != clamped { pauseSeconds = clamped; return }
            preferences?.set(clamped, forKey: Self.pauseKey)
        }
    }

    /// Shared project folder. Antigravity requires an explicit path.
    var codeTaskFolder: String = "" {
        didSet {
            if oldValue != codeTaskFolder { tasks.folderChanged() }
            let trimmed = codeTaskFolder.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                preferences?.removeObject(forKey: VikCodeTask.folderKey)
            } else {
                preferences?.set(trimmed, forKey: VikCodeTask.folderKey)
            }
        }
    }

    private var micNote: String { keepMicOpen || isTextExchange ? "" : "Микрофон выключен · " }
    private var hint: String { capture.isRecording ? "" : " Включи запись, чтобы продолжить." }

    var isResponding: Bool { phase == .finishing || phase == .thinking || phase == .speaking }
    var status: String {
        switch phase {
        case .idle:
            if !request.isEmpty && answer.isEmpty { return "Запрос остановлен" }
            if answerWait != nil { return "Алёна ждёт ответа — можно без имени" }
            if let workSession { return "Вместе: \(Self.clipped(workSession.task, limit: 60)) · скажи «Алёна»" }
            return wantsWakeStandby && !capture.isRecording ? "Скажи «Алёна» — слышу и без записи" : "Скажи «Алёна»"
        case .listening: return request.isEmpty ? "Алёна слушает…" : "Алёна слушает: \(request)"
        case .finishing: return "\(micNote)завершаю live-текст…"
        case .thinking: return "\(micNote)Алёна думает…"
        case .speaking: return "\(micNote)Алёна отвечает…"
        case .failed: return "Алёна не ответила"
        }
    }
    var compactText: String {
        if !answer.isEmpty, isResponding { return "\(micNote)Алёна: \(answer)" }
        return status
    }

    /// One short line for the on-screen banner while an exchange is in progress.
    /// Nil when idle or failed: a finished reply stays in the HUD only.
    var banner: StudioSaveConfirmation.Line? {
        switch phase {
        case .idle, .failed:
            guard let offer = secretaryOffer, enabled else { return nil }
            return .init(message: "Алёна: \(offer.question)", systemImage: "tray.full", actions: [
                .init(title: "Запустить", isPrimary: true) { [weak self] in self?.answerSecretaryOffer(.run) },
                .init(title: "Не сейчас") { [weak self] in self?.answerSecretaryOffer(.decline) },
            ])
        case .listening:
            let heard = Self.clipped(request, limit: 60, keepsEnd: true)
            return .init(message: heard.isEmpty ? status : "Алёна слушает: \(heard)", systemImage: "waveform")
        case .finishing, .thinking, .speaking:
            let current = nowSpeaking.isEmpty
                ? answer.split(whereSeparator: \.isNewline).first.map(String.init) ?? "" : nowSpeaking
            let said = Self.clipped(Self.withoutCitations(current), limit: 160)
            return .init(message: said.isEmpty ? status : "\(micNote)Алёна: \(said)",
                         systemImage: phase == .speaking ? "speaker.wave.2.fill" : "ellipsis.bubble",
                         words: phase == .speaking ? spokenWords : nil)
        }
    }

    /// `[N:ID]`, `[b12]`, `[D2]`, several in one bracket, and a bare note UUID
    /// the model sometimes writes instead (replay 2026-11-07): never read aloud.
    nonisolated static let citationPattern =
        #"\s*\[(?:D\d+|b\d+|N:[A-Za-z0-9-]+)(?:\s*[,;]\s*(?:D\d+|b\d+|N:[A-Za-z0-9-]+))*\]|\s*\(?\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b\)?"#

    nonisolated static func withoutCitations(_ text: String) -> String {
        text.replacingOccurrences(of: citationPattern, with: "", options: .regularExpression)
    }

    static func clipped(_ text: String, limit: Int, keepsEnd: Bool = false) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > limit else { return text }
        return keepsEnd ? "…" + text.suffix(limit) : text.prefix(limit) + "…"
    }

    @ObservationIgnored private let capture: any VikCapturing
    @ObservationIgnored private let voice: any VikVoicePlaying
    @ObservationIgnored private let document: () -> String
    @ObservationIgnored private let stream: ReplyStream?
    @ObservationIgnored private let openCodeTask: (URL) -> Bool
    /// Starts a secretary pass; nil when it started, else why not (spoken as is).
    @ObservationIgnored private let runSecretary: () -> String?
    @ObservationIgnored private let isPrivate: () -> Bool
    /// The whole library for `search_notes`; nil leaves the tool reporting it unavailable.
    @ObservationIgnored private let library: VikLibrary?
    /// The secretary's `review_queue.md` of the open document's workspace, if any.
    @ObservationIgnored private let reviewQueue: () -> URL?
    @ObservationIgnored private let preferences: UserDefaults?
    @ObservationIgnored private let finalizationTimeout: Duration
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var turn: Task<Void, Never>?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var serial = UUID()
    @ObservationIgnored private var draftFile: URL?
    @ObservationIgnored private var handled: Set<URL> = []
    @ObservationIgnored private var leaseRevision: UInt64 = 0
    @ObservationIgnored private var sourceFile: URL?
    @ObservationIgnored private var resumeAfterReply = false
    /// True while Алёна reopens the capture she closed: the host plays her cue, not the start cue.
    @ObservationIgnored private(set) var isResumingCapture = false
    @ObservationIgnored private var streamFinished = false
    /// A typed exchange stopped speaking (the user was not quiet); the rest stays text.
    @ObservationIgnored private var textMuted = false
    @ObservationIgnored private var voiceBusy = false
    /// Lines handed to the voice and not yet started, in order (acknowledgements included).
    @ObservationIgnored private var queuedLines: [String] = []
    @ObservationIgnored private var started = Date()
    @ObservationIgnored private var detectedAt: Date?
    @ObservationIgnored private var firstSound = false
    @ObservationIgnored private var prefetch: Prefetch?
    /// What the model's action tools did in this exchange; saved with the reply.
    @ObservationIgnored private var actionLog: [String] = []
    @ObservationIgnored private var draftOpened = false
    /// Local spoken acknowledgement while the model is still silent; nil = off.
    /// No model call: a fixed phrase through the same local voice.
    @ObservationIgnored private let acknowledgeAfter: Duration?
    @ObservationIgnored private var acknowledgement: Task<Void, Never>?
    /// Acknowledgement lines queued ahead of the reply; their start is not the reply's first audio.
    @ObservationIgnored private var acknowledgementLines = 0
    static let acknowledgementPhrase = "Секунду."
    /// Second fixed phrase when the model is still silent long after the first; nil = off.
    @ObservationIgnored private let reassureAfter: Duration?
    static let reassurancePhrase = "Ещё читаю, подожди."

    init(capture: any VikCapturing, voice: any VikVoicePlaying,
         document: @escaping () -> String = { "" },
         isPrivate: @escaping () -> Bool = { PrivateMode.isEnabled },
         preferences: UserDefaults? = nil,
         finalizationTimeout: Duration = .seconds(20),
         acknowledgeAfter: Duration? = .milliseconds(1200),
         reassureAfter: Duration? = .seconds(10),
         openCodeTask: @escaping (URL) -> Bool = { StoragePaths.isTestProcess ? false : NSWorkspace.shared.open($0) },
         runSecretary: @escaping () -> String? = { "Секретарь здесь недоступен." },
         library: VikLibrary? = nil,
         reviewQueue: @escaping () -> URL? = { nil },
         taskStore: VikTasks? = nil,
         stream: ReplyStream? = nil) {
        self.tasks = taskStore ?? VikTasks(file: StoragePaths.isTestProcess
            ? StoragePaths.baseDirectory().appendingPathComponent("VikTests/\(UUID()).json") : nil, isPrivate: isPrivate)
        self.capture = capture
        self.voice = voice
        self.document = document
        self.isPrivate = isPrivate
        self.preferences = preferences
        self.finalizationTimeout = finalizationTimeout
        self.acknowledgeAfter = acknowledgeAfter
        self.reassureAfter = reassureAfter
        self.enabled = preferences?.object(forKey: "WimmStudio.vikEnabled") as? Bool ?? true
        self.keepMicOpen = preferences?.bool(forKey: Self.keepMicOpenKey) ?? false
        self.listensWithoutRecording = preferences?.bool(forKey: Self.listensWithoutRecordingKey) ?? false
        self.pauseSeconds = max(0, preferences?.object(forKey: Self.pauseKey) as? Double ?? Self.defaultPauseSeconds)
        self.codeTaskFolder = preferences?.string(forKey: VikCodeTask.folderKey) ?? ""
        self.stream = stream
        self.openCodeTask = openCodeTask
        self.runSecretary = runSecretary
        self.library = library
        self.reviewQueue = reviewQueue
    }

    /// Plays a short local voice sample from Settings when Alyona is idle and
    /// playback will not bleed into an open microphone without headphones.
    var canPreviewVoice: Bool {
        (phase == .idle || phase == .failed) && (!capture.isRecording || keepMicOpen)
    }

    func prepareVoice() {
        voice.prepare()
    }

    func previewVoice(_ sample: String = "Привет, я Алёна.") {
        guard canPreviewVoice else { return }
        voice.stop()
        voice.prepare()
        voice.enqueue(sample)
    }

    /// Shows the question with two buttons at once; the voice asks only in a pause.
    /// Returns false when Alyona is busy, off or private.
    @discardableResult
    func offerSecretary(pending: Int, bytes: Int, now: Date = Date()) -> Bool {
        guard enabled, !isPrivate(), phase == .idle || phase == .failed else { return false }
        if phase == .failed { phase = .idle; errorMessage = nil }
        showSecretaryOffer(VikSecretaryOffer(pending: pending, bytes: bytes, at: now), spoken: false)
        speakOfferIfQuiet()
        return true
    }

    /// `spoken` true when Alyona's own reply already says it (the user asked for a pass).
    private func showSecretaryOffer(_ offer: VikSecretaryOffer, spoken: Bool) {
        secretaryOffer = offer
        offerSpoken = spoken
        log("[Vik] secretary_offer pending=\(offer.pending) bytes=\(offer.bytes) asked=\(spoken)")
        offerExpiry?.cancel()
        offerExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(VikSecretaryOffer.answerWindow)) } catch { return }
            self?.clearSecretaryOffer(reason: "expired")
        }
    }

    /// Alyona never interrupts on her own: an unprompted line waits until the user is
    /// not speaking. The microphone off, or headphones with a pause since the last word.
    /// Recording without headphones it stays unspoken: it would land in the note.
    var userIsQuiet: Bool {
        if !capture.isRecording { return !capture.isBusy }
        guard keepMicOpen, !capture.isSending else { return false }
        guard let quiet = capture.quietAfterSpeech else { return capture.liveText.isEmpty }
        return quiet.seconds >= VikSecretaryOffer.quietBeforeSpeaking
    }

    private func speakOfferIfQuiet() {
        guard let offer = secretaryOffer, !offerSpoken, enabled, !isPrivate(), phase == .idle,
              offer.isFresh(), userIsQuiet else { return }
        offerSpoken = true
        log("[Vik] secretary_offer_spoken")
        voice.prepare()
        voice.enqueue(offer.question)
    }

    /// A button press: same decision as the spoken yes/no, shown instead of spoken.
    func answerSecretaryOffer(_ command: VikSecretaryCommand) {
        guard secretaryOffer != nil else { return }
        let message = decideSecretary(command)
        if phase == .idle { voice.stop() }
        onNotice?(message)
    }

    private func clearSecretaryOffer(reason: String) {
        guard secretaryOffer != nil else { return }
        log("[Vik] secretary_offer_end reason=\(reason)")
        secretaryOffer = nil
        offerExpiry?.cancel(); offerExpiry = nil
    }

    func startMonitoring() {
        guard monitor == nil else { return }
        if enabled, !isPrivate(), !StoragePaths.isTestProcess { voice.prepare() }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func shutdown() {
        tasks.suspend()
        monitor?.cancel(); monitor = nil
        capture.setWakeStandby(nil)
        offerExpiry?.cancel(); offerExpiry = nil
        answerWait = nil
        cancel(reason: "shutdown")
    }

    /// The note opened by `listenForQuestion`: the name was already said to the outside
    /// trigger (Siri), so everything spoken in this one note is the question.
    @ObservationIgnored private var addressedFile: URL?

    /// The question in `text`: what follows the name, or the whole text of the addressed note.
    private func question(in text: String, file: URL?) -> String? {
        if let query = VikRequest.extract(from: text) { return query }
        guard let file, file == addressedFile else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An outside trigger called her by name (the Shortcuts command Siri runs): one note
    /// opens and all of it is the question. Recording that is already on rolls to a fresh
    /// note instead and goes on after the reply. No model call here; the microphone opens
    /// only now, by the user's own command.
    func listenForQuestion() async {
        guard enabled else { return }
        guard !isPrivate() else { fail("Алёна недоступна в приватном режиме."); return }
        if isResponding { cancel(reason: "asked_again") }
        guard !capture.isBusy, !capture.isSending else { return }
        if capture.isRecording { await capture.send() } else { await capture.startSingleNote() }
        guard capture.isRecording, let file = capture.recordingURL else { return }
        addressedFile = file
        log("[Vik] asked_by_command source=\(file.lastPathComponent)")
        tick()
    }

    /// Only observes the draft and privacy. Submission uses CaptureSession's
    /// existing silence event; live-text stability is not an ASR completion signal.
    func tick() {
        updateWakeStandby()
        guard enabled else { endWorkSession(reason: "disabled"); endAnswerWait(reason: "disabled"); return }
        if let wait = answerWait, workClock() >= wait.until { endAnswerWait(reason: "expired") }
        if tasks.draft != nil { tasks.expireDraft() }
        if !tasks.phoneDrafts.isEmpty { tasks.expirePhoneDrafts() }
        if !isPrivate(), phase == .idle { speakOfferIfQuiet() }
        if !isPrivate() { followWorkSession() }
        if isPrivate() {
            if tasks.running || tasks.draft != nil || tasks.announcement != nil { tasks.suspend() }
            endWorkSession(reason: "private")
            endAnswerWait(reason: "private")
            if isResponding || phase == .listening ||
                (capture.isRecording && question(in: capture.liveText, file: capture.recordingURL) != nil &&
                 capture.recordingURL.map { !handled.contains($0) } == true) {
                if let file = capture.recordingURL { handled.insert(file) }
                fail("Алёна недоступна в приватном режиме.")
            }
            return
        }
        if phase == .idle, tasks.announcement != nil, secretaryOffer == nil, answerWait == nil,
           !isResumingCapture, userIsQuiet, let message = tasks.takeAnnouncement() {
            announceTask(message)
        }
        if isResponding, isTextExchange {
            // A typed reply owns no capture: only a new spoken address replaces it.
            guard capture.isRecording, let file = capture.recordingURL, !handled.contains(file),
                  question(in: capture.liveText, file: file) != nil else { return }
            cancel(reason: "new_address")
        }
        if isResponding {
            guard keepMicOpen else {
                if !ownsCapture { cancel(reason: "lease_lost") }
                else if phase != .finishing && (capture.isRecording || capture.isBusy) { cancel(reason: "capture_active") }
                return
            }
            // Open microphone: the next note can stop the reply by voice, and
            // a new address replaces it.
            guard capture.isRecording, let file = capture.recordingURL, file != sourceFile else { return }
            if question(in: capture.liveText, file: file) != nil {
                cancel(reason: "new_address")
            } else if VikRequest.isStop(capture.liveText) {
                cancel(reason: "stop_phrase")
                return
            } else {
                // In owner mode the new file itself is the signal, even before ASR.
                guard phase == .speaking, voiceBusy, !capture.isSending, !handled.contains(file),
                      capture.ownerVoiceOnly ? capture.ownerMatchedFile == file :
                          (capture.isSpeech && !capture.liveText.isEmpty) else { return }
                cancel(reason: "interrupted")
                interruption = file
                addressedFile = file
                answerFile = file
            }
        }
        guard capture.isRecording, !capture.isSending, let file = capture.recordingURL else { return }
        if draftFile != file {
            draftFile = file
            detectedAt = nil
            dropPrefetch()
            if phase == .listening { phase = .idle; request = "" }
        }
        guard !handled.contains(file) else { return }
        if interruption == file, VikRequest.isStop(capture.liveText),
           VikRequest.extract(from: capture.liveText) == nil {
            addressedFile = nil
            interruption = nil
            cancel(reason: "stop_phrase")
            return
        }
        adoptAnswer(file: file)
        guard let query = question(in: capture.liveText, file: file) else {
            if phase == .listening { phase = .idle; request = ""; detectedAt = nil; dropPrefetch() }
            return
        }
        if phase != .listening {
            requestOrigin = .spoken(file)
            phase = .listening
            isTextExchange = false
            detectedAt = Date()
            listeningCue = ListeningCue(next: workClock().addingTimeInterval(12))
            errorMessage = nil; answer = ""; savedReply = nil
            voice.prepare()
            voice.warmUp()
            startPrefetch(file: file)
            if stream == nil { library?.prewarm() }
        }
        request = query
        // Spoken Send has the same authority as the button, even on a noisy mic.
        if VikRequest.endsWithOver(query) {
            log("[Vik] spoken_send")
            submit(silenceRevision: nil)
            return
        }
        let pause = file == answerFile ? max(pauseSeconds, Self.answerPauseSeconds) : pauseSeconds
        if !query.isEmpty, pauseSeconds > 0, let quiet = capture.quietAfterSpeech, quiet.seconds >= pause {
            submit(silenceRevision: quiet.revision)
        } else {
            listenAlong(query)
        }
    }

    /// Her reply asked him something: the wait opens when she has finished speaking.
    private func waitForAnswer() {
        let recording = capture.isRecording ? capture.recordingURL : nil
        answerWait = AnswerWait(until: workClock().addingTimeInterval(Self.answerWindow), heardFile: recording,
                                heardText: recording == nil ? "" : capture.liveText)
        log("[Vik] answer_wait seconds=\(Int(Self.answerWindow))")
    }

    private func endAnswerWait(reason: String) {
        guard answerWait != nil else { return }
        log("[Vik] answer_wait_end reason=\(reason)")
        answerWait = nil
    }

    /// The first note in which he speaks after her question is the answer: all of it is
    /// the request, like a note opened by `listenForQuestion`. A note that says her name
    /// is an ordinary address. One note only; no model call here.
    private func adoptAnswer(file: URL) {
        guard let wait = answerWait else { return }
        let text = capture.liveText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              file != wait.heardFile || text != wait.heardText else { return }
        answerWait = nil
        guard VikRequest.extract(from: text) == nil else { log("[Vik] answer_wait_end reason=addressed"); return }
        addressedFile = file; answerFile = file
        log("[Vik] answer_adopted source=\(file.lastPathComponent)")
    }

    /// Starts (or renames) working together. `since` is the date of the note that asked.
    func startWorkSession(task: String, since: Date? = nil) {
        let now = workClock()
        workSession = VikWorkSession(task: task, startedAt: since ?? now)
        workPace = VikWorkPace(lastHeard: now)
        workLiveText = capture.isRecording ? capture.liveText : ""
        log("[Vik] work_session_start")
    }

    /// The user's word, the panel button, private mode, Alyona switched off, or long silence.
    func endWorkSession(reason: String = "button") {
        guard workSession != nil else { return }
        log("[Vik] work_session_end reason=\(reason)")
        workSession = nil
        if isCheckIn, isResponding { cancel(reason: "work_session_end") }
    }

    /// Speech moves the session's clock. Five minutes without it ask the model once
    /// whether to say a line; nothing else in a session calls a model by itself.
    private func followWorkSession() {
        guard workSession != nil else { return }
        let now = workClock()
        let live = capture.isRecording ? capture.liveText : ""
        if live != workLiveText {
            workLiveText = live
            if !live.isEmpty { workPace.heard(now) }
        }
        guard phase == .idle || phase == .failed, !capture.isBusy, !capture.isSending,
              workPace.isDue(now: now) else { return }
        if workPace.isAbandoned {
            endWorkSession(reason: "silence")
            onNotice?("Работу вместе закончила: давно тишина.")
            return
        }
        checkInQuiet = workPace.quiet(now: now)
        workPace.checkedIn(now)
        invalidate()
        dropPrefetch()
        // Like a typed question it owns no capture and is spoken only while the user is quiet.
        isTextExchange = true; isCheckIn = true
        requestOrigin = .automatic
        sourceFile = nil
        request = VikWorkSession.checkInRequest(quiet: checkInQuiet); answer = ""; errorMessage = nil; savedReply = nil
        resumeAfterReply = false
        started = Date(); firstSound = false; detectedAt = nil
        log("[Vik] work_check_in quiet_min=\(VikWorkSession.minutes(checkInQuiet)) unanswered=\(workPace.unanswered) recording=\(capture.isRecording)")
        runReply(note: nil)
    }

    /// Called at the audio gate's normal silence boundary. This consumes that
    /// event before a new file starts. The ordinary note-split delay is unchanged.
    func silenceDetected(revision: UInt64? = nil) -> Bool {
        tick()
        guard enabled, !isPrivate(), phase == .listening, !request.isEmpty else { return false }
        if keepMicOpen {
            // Not consumed: the host rolls the note over as usual.
            guard let file = draftFile, capture.recordingURL == file,
                  capture.isRecording, !capture.isSending else { return false }
            waitForFinalText(file: file, query: request, resume: false)
            return false
        }
        sendNow(silenceRevision: revision)
        return isResponding
    }

    /// A question typed in the panel, beside the spoken one. Same private-mode
    /// refusal; the typed text stands in for the note. What can be
    /// said can be typed (user's decision 2026-12-02): the same fixed phrases and
    /// action tools. Capture is never closed, sent or reopened by the exchange itself
    /// (only by a typed «закончи запись»). The voice reads the reply only while the
    /// user is quiet (`userIsQuiet`). False when Alyona is off or a spoken exchange
    /// is under way.
    @discardableResult
    func ask(text: String) -> Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !query.isEmpty, phase != .listening, !isResponding || isTextExchange else { return false }
        if isResponding { cancel(reason: "new_text") }
        invalidate()
        // The reads started while typing are kept for this question (`typingStarted`).
        if prefetch?.typed != true { dropPrefetch() }
        if stream == nil { library?.prewarm() }
        isTextExchange = true
        requestOrigin = .typed
        sourceFile = nil
        request = query; answer = ""; errorMessage = nil; savedReply = nil
        resumeAfterReply = false
        started = Date(); firstSound = false; detectedAt = nil
        log("[Vik] text_question chars=\(query.count) recording=\(capture.isRecording) keep_mic=\(keepMicOpen)")
        guard !isPrivate() else { fail("Алёна недоступна в приватном режиме."); return true }
        guard query.utf8.count <= 64_000 else { fail("Вопрос слишком длинный для одного запроса."); return true }
        runReply(note: nil)
        return true
    }

    /// The first keystroke of a typed question: the same local reads the question will
    /// need (outline, the hour's notes) and the library load start now instead of at
    /// Enter, where they cost 2.4–2.8 s and 1.6–3.2 s of silence (2026-11-22). No
    /// model call; nothing is read that the question itself would not read.
    func typingStarted() {
        guard enabled, stream == nil, !isPrivate(), phase == .idle || phase == .failed else { return }
        let source = capture.recordingURL ?? Self.typedSource
        if let prefetch, prefetch.typed, prefetch.file == source,
           Self.typedPrefetchIsFresh(made: prefetch.made) { return }
        startPrefetch(file: source, typed: true)
        library?.prewarm()
    }

    /// A typed question's early reads are frozen when typing began: older than this
    /// they could miss a note recorded meanwhile, so the question reads again.
    nonisolated static let typedPrefetchLifetime: TimeInterval = 60
    nonisolated static func typedPrefetchIsFresh(made: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(made) <= typedPrefetchLifetime
    }

    /// Where a typed question stands when nothing is recording: no file, so the
    /// note reads count back from now.
    static var typedSource: URL { StoragePaths.baseDirectory().appendingPathComponent("vik-typed-question") }

    /// Stops the voice of a typed reply; the text keeps streaming.
    private func muteTextReply(reason: String) {
        guard isTextExchange, !textMuted else { return }
        textMuted = true
        log("[Vik] text_reply_muted reason=\(reason)")
        acknowledgement?.cancel(); acknowledgement = nil
        acknowledgementLines = 0
        queuedLines = []
        nowSpeaking = ""
        spokenWords = nil
        voice.stop()
        voiceBusy = false
        if phase == .speaking { phase = .thinking }
        finishIfReady()
    }

    /// Invoked synchronously before any explicit capture command (all UI,
    /// hotkeys, document controls and external commands share this boundary).
    func captureWillAct(_ action: CaptureSession.UserAction) {
        // A typed reply never depended on the note; it only stops talking
        // when the microphone may hear it.
        if isTextExchange, isResponding {
            if !keepMicOpen { muteTextReply(reason: "capture_\(action)") }
            return
        }
        // Sending a note keeps the microphone open and is no reason to cut the reply.
        if keepMicOpen, action == .send, isResponding { return }
        if action == .stop, !isResponding, enabled, !isPrivate(), capture.isRecording,
           let file = capture.recordingURL, !handled.contains(file),
           let query = question(in: capture.liveText, file: file), !query.isEmpty {
            waitForFinalText(file: file, query: query, resume: false)
        } else {
            cancel(reason: "capture_\(action)")
        }
    }

    /// A note the name opened is closing by silence, Send or its time limit, not by a
    /// command: a question in it is answered from its final text, like at Stop.
    func wakeNoteClosing() {
        guard !isResponding else { return }
        if enabled, !isPrivate(), capture.isRecording, let file = capture.recordingURL, !handled.contains(file),
           let query = question(in: capture.liveText, file: file), !query.isEmpty {
            waitForFinalText(file: file, query: query, resume: false)
        } else if phase == .listening {
            cancel(reason: "wake_note_closed")
        }
    }

    /// The dictated question shows in the panel's input field; when the user edits it
    /// there, it is his text from now on: the spoken request stops (its note stays an
    /// ordinary note, nothing is sent on the pause) and the edited text goes as a typed
    /// question when he sends it.
    func takeOverDictation() {
        guard phase == .listening, !isTextExchange else { return }
        cancel(reason: "edited_in_panel")
        request = ""
    }

    func sendNow(silenceRevision: UInt64? = nil) {
        tick()
        submit(silenceRevision: silenceRevision)
    }

    private func submit(silenceRevision: UInt64?) {
        guard enabled, !isPrivate(), phase == .listening, !request.isEmpty,
              let file = draftFile, capture.recordingURL == file,
              capture.isRecording, !capture.isSending else { return }
        if keepMicOpen {
            // Arm the reply, then roll the note like the ordinary Send.
            waitForFinalText(file: file, query: request, resume: false)
            Task { [capture] in await capture.send() }
            return
        }
        // A note the name opened with recording off leaves it off after the reply.
        waitForFinalText(file: file, query: request, resume: !capture.openedByWake)
        let token = serial, revision = leaseRevision
        turn = Task { [weak self] in
            guard let self, self.serial == token else { return }
            guard self.ownsCapture else {
                // The note changed under the request: nothing will close it or deliver its final text.
                log("[Vik] close_skipped lease_lost")
                self.cancel(reason: "lease_lost"); return
            }
            let stopped = await self.capture.stop(ifUnchangedSince: revision, recordingURL: file,
                                                  silenceRevision: silenceRevision)
            guard self.serial == token else { return }
            if !stopped {
                log("[Vik] close_refused")
                self.handled.remove(file)
                self.invalidate()
                self.phase = .idle
                self.tick()
            }
            else { self.latency("capture_closed") }
        }
    }

    /// A final result is evidence for the pending source, never permission to
    /// interrupt a different recording. Failure never silently uses the draft.
    func liveFinalized(_ file: URL, revision: UInt64, result: Result<String, Error>) {
        guard phase == .finishing, sourceFile == file, keepMicOpen || leaseRevision == revision else {
            if isResponding {
                log("[Vik] final_text_ignored phase=\(phase) same_file=\(sourceFile == file) lease=\(leaseRevision) revision=\(revision)")
            }
            return
        }
        guard keepMicOpen || (ownsCapture && !capture.isRecording && !capture.isBusy) else {
            log("[Vik] final_text_revoked owns=\(ownsCapture) recording=\(capture.isRecording) busy=\(capture.isBusy)")
            cancel(reason: "final_text_revoked"); return
        }
        guard !isPrivate() else { fail("Алёна недоступна в приватном режиме."); return }
        deadline?.cancel(); deadline = nil
        latency("final_text")
        switch result {
        case .failure:
            fail("Не удалось завершить live-текст. Запрос не отправлен.\(hint)")
        case .success(let note):
            guard let query = question(in: note, file: file), !query.isEmpty else {
                fail("В финальном live-тексте нет полного обращения. Запрос не отправлен.\(hint)")
                return
            }
            guard note.utf8.count <= 64_000 else {
                fail("Заметка слишком длинная для одного запроса. Она сохранена; задай вопрос отдельной записью.")
                return
            }
            if VikRequest.endsWithOver(query), let boundary = query.lastIndex(where: \.isWhitespace) {
                request = String(query[..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                request = query
            }
            runReply(note: note)
        }
    }

    /// The note the current exchange was asked in; the HUD shows the reply under it.
    enum RequestOrigin: Equatable { case spoken(URL), typed, automatic }
    private(set) var requestOrigin: RequestOrigin = .automatic
    var replySource: URL? {
        if case .spoken(let file) = requestOrigin { return file }
        return nil
    }

    /// Hides a finished exchange from the HUD. The saved reply file stays.
    func dismiss() {
        guard !isResponding, phase != .listening else { return }
        request = ""; answer = ""; errorMessage = nil; savedReply = nil
        isTextExchange = false
        phase = .idle
    }

    /// `reason` goes to the log only: a reply that ends without `playback_complete`
    /// must say why (stop phrase, new address, capture command, lost lease…).
    func cancel(reason: String = "user") {
        dropPrefetch()
        if isResponding || phase == .listening {
            logEnd(reason)
            if let file = isResponding ? sourceFile : draftFile { handled.insert(file) }
            phase = .idle
        }
        invalidate()
    }

    /// A typed exchange holds no capture lease, so nothing about capture revokes it.
    private var ownsCapture: Bool {
        isTextExchange || keepMicOpen ||
            (capture.actionRevision == leaseRevision && capture.recordingURL == sourceFile)
    }

    private func invalidate() {
        serial = UUID()
        turn?.cancel(); turn = nil
        deadline?.cancel(); deadline = nil
        acknowledgement?.cancel(); acknowledgement = nil
        acknowledgementLines = 0
        voice.onIdle = nil; voice.onStarted = nil; voice.onFailure = nil; voice.onWords = nil
        voice.stop()
        resumeAfterReply = false
        voiceBusy = false
        streamFinished = false
        textMuted = false
        isCheckIn = false
        isTaskReply = false
        queuedLines = []
        nowSpeaking = ""
        spokenWords = nil
    }

    private func fail(_ message: String) {
        // Fixed wording only: the reason a request died must be readable after the fact.
        log("[Vik] failed phase=\(phase) reason=\(message.prefix(60))")
        cancel(reason: "failed")
        phase = .failed
        errorMessage = message
    }

    private func waitForFinalText(file: URL, query: String, resume: Bool) {
        invalidate()
        let token = serial
        isTextExchange = false
        requestOrigin = .spoken(file)
        sourceFile = file
        leaseRevision = capture.actionRevision
        handled.insert(file)
        request = query; answer = ""; errorMessage = nil; savedReply = nil
        resumeAfterReply = resume
        started = Date()
        firstSound = false
        phase = .finishing
        // Entering this phase was silent; a HUD stuck on «завершаю live-текст…» could not be told
        // apart from a stale screen (2026-11-17).
        log("[Vik] finishing source=\(file.lastPathComponent) keep_mic=\(keepMicOpen) resume=\(resume)")
        let timeout = finalizationTimeout
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.serial == token, self.phase == .finishing else { return }
            guard self.ownsCapture else { log("[Vik] final_text_deadline lease_lost"); self.cancel(reason: "lease_lost"); return }
            self.fail("Live-текст не завершился вовремя. Запрос не отправлен.\(self.hint)")
        }
    }

    private func isCurrentReply(_ token: UUID) -> Bool {
        serial == token && ownsCapture && !Task.isCancelled
    }

    /// `note` is nil for a typed question: only the typed text goes to the model.
    private func runReply(note: String?) {
        let token = serial, checkIn = isCheckIn, quiet = checkInQuiet
        isTaskReply = false
        phase = .thinking
        endAnswerWait(reason: "new_exchange")
        actionLog = []; draftOpened = false
        voice.prepare()
        voice.onStarted = { [weak self] in
            guard let self, self.serial == token, self.ownsCapture, self.isResponding else { return }
            let line = self.queuedLines.isEmpty ? "" : self.queuedLines.removeFirst()
            if self.acknowledgementLines > 0 {
                // The fixed acknowledgement: Vik is still thinking, the reply has not started.
                self.acknowledgementLines -= 1
                self.latency("ack_audio")
                return
            }
            self.phase = .speaking
            if !line.isEmpty { self.nowSpeaking = line }
            if !self.firstSound {
                self.firstSound = true
                self.latency("first_audio")
                if let detectedAt = self.detectedAt {
                    log("[Vik] address_to_audio_ms=\(Int(Date().timeIntervalSince(detectedAt) * 1000))")
                }
            }
        }
        voice.onWords = { [weak self] words in
            // Only the reply: the fixed «Секунду.» leaves the phase at thinking.
            guard let self, self.serial == token, self.ownsCapture, self.phase == .speaking else { return }
            self.spokenWords = words
        }
        voice.onIdle = { [weak self] in
            guard let self, self.serial == token, self.ownsCapture else { return }
            self.voiceBusy = false
            self.finishIfReady()
        }
        voice.onFailure = { [weak self] in
            guard let self, self.serial == token, self.ownsCapture, self.isResponding else { return }
            // Keep the text stream running. A failed voice has no authority to
            // restart capture; the user can read the reply and start recording.
            self.errorMessage = "Не удалось озвучить. Ответ доступен текстом.\(self.hint)"
            self.resumeAfterReply = false
            self.voiceBusy = false
            self.voice.onIdle = nil; self.voice.onStarted = nil; self.voice.onWords = nil
            self.spokenWords = nil
            self.voice.stop()
            self.finishIfReady()
        }
        if let delay = acknowledgeAfter, !checkIn {
            let second = reassureAfter.flatMap { $0 > delay ? $0 - delay : nil }
            acknowledgement = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard self?.acknowledge(token, stage: "ack", phrase: Self.acknowledgementPhrase) == true,
                      let second else { return }
                do { try await Task.sleep(for: second) } catch { return }
                _ = self?.acknowledge(token, stage: "reassure", phrase: Self.reassurancePhrase)
            }
        }
        turn = Task { [weak self] in
            guard let self else { return }
            let doc = self.document(), query = self.request
            let work = self.workSession
            let input = VikModelRequest(query: query, note: note, quiet: checkIn ? quiet : nil)
            let asked = input.asked
            let command = input.command
            guard self.isCurrentReply(token) else { return }
            guard !self.isPrivate() else { self.fail("Алёна недоступна в приватном режиме."); return }
            // A typed question reads notes before now, the note being recorded excluded.
            guard let source = self.sourceFile ?? (note == nil ? self.capture.recordingURL ?? Self.typedSource : nil)
            else { return }
            // The reads started at the address are reused when they cover this note and document.
            let early = self.prefetch.flatMap {
                $0.file == source && $0.document == doc && $0.typed == (note == nil) &&
                    (!$0.typed || Self.typedPrefetchIsFresh(made: $0.made)) ? $0 : nil
            }
            if early == nil { self.dropPrefetch() }
            let reader = early?.reader ?? self.contextTools(document: doc, source: source, isAllowed: { [weak self] in
                await self?.allowsContext(token) ?? false
            })
            let tools = self.timed(reader.tools + (asked.map { self.actionTools(note: $0, source: source, token: token) } ?? []))
            let reply: AsyncThrowingStream<String, Error>
            let offered = self.secretaryOffer?.isFresh() == true
            if asked != nil, let decision = VikSecretaryCommand.parse(command, offered: offered) { reply = self.secretaryReply(decision) }
            else if asked != nil, let operation = VikTaskCommand.parse(command)
                        ?? (self.tasks.draft == nil ? nil : VikTaskCommand.answer(command)) {
                self.isTaskReply = true
                let unaddressed = self.answerFile == source && !self.isTextExchange && VikRequest.extract(from: note ?? "") == nil
                let message = (operation == .start || operation == .resume) && unaddressed
                    ? "Для запуска обратись ко мне по имени или нажми кнопку в панели."
                    : self.tasks.handle(operation, folder: self.codeTaskFolder)
                reply = AsyncThrowingStream { $0.yield(message); $0.finish() }
            }
            else if let asked, let task = VikCodeTask.extract(from: command) { reply = self.codeTaskReply(task, note: asked, source: source) }
            else if let stream = self.stream { reply = stream(query, note ?? "", tools) }
            else {
                let message: String
                do {
                    message = try await input.prepare(reader: reader, prefetched: early?.context, work: work)
                } catch {
                    guard self.isCurrentReply(token) else { return }
                    self.fail(PrivateMode.isRefusal(error) ? "Алёна недоступна в приватном режиме." :
                                "\(error.localizedDescription).\(self.hint)")
                    return
                }
                guard self.isCurrentReply(token) else { return }
                guard !self.isPrivate() else { self.fail("Алёна недоступна в приватном режиме."); return }
                self.latency("context_preloaded")
                let search = GeminiChatStream.WebSearch { [weak self] queries in await self?.searched(queries, token: token) }
                reply = VikModelRequest.stream(message: message, tools: tools, search: search)
            }
            do {
                var sentences = VikSentences()
                for try await piece in reply {
                    guard self.isCurrentReply(token) else { return }
                    guard !self.isPrivate() else { self.fail("Алёна недоступна в приватном режиме."); return }
                    if self.answer.isEmpty { self.latency("first_text") }
                    self.answer += piece
                    // A check-in may be the one word for "nothing to say": heard whole before any of it is spoken.
                    if !checkIn { for sentence in sentences.append(piece) { self.speak(sentence) } }
                }
                guard self.isCurrentReply(token) else { return }
                if checkIn, VikWorkSession.isSilent(self.answer) {
                    self.logEnd("check_in_silent")
                    self.request = ""; self.answer = ""
                    self.phase = .idle
                    self.invalidate()
                    return
                }
                guard !self.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.fail("Модель вернула пустой ответ.\(self.hint)")
                    return
                }
                if checkIn { for sentence in sentences.append(self.answer) { self.speak(sentence) } }
                for sentence in sentences.append("", final: true) { self.speak(sentence) }
                // Not spoken (he is talking, or recording without headphones): shown instead.
                if checkIn, self.textMuted { self.onNotice?(Self.withoutCitations(self.answer)) }
                let readContext = await reader.transcript()
                guard self.isCurrentReply(token), !self.isPrivate() else { return }
                self.persist(note: note, context: ([readContext] + self.actionLog).filter { !$0.isEmpty }.joined(separator: "\n\n"))
                self.latency("response_complete")
                self.streamFinished = true
                self.finishIfReady()
            } catch {
                guard self.isCurrentReply(token) else { return }
                self.fail(PrivateMode.isRefusal(error) ? "Алёна недоступна в приватном режиме." :
                            "\(error.localizedDescription).\(self.hint)")
            }
        }
    }

    /// Speaks a fixed phrase while the model is still silent. No model call.
    private func acknowledge(_ token: UUID, stage: String, phrase: String) -> Bool {
        guard serial == token, phase == .thinking, answer.isEmpty, ownsCapture, !isPrivate() else { return false }
        latency(stage)
        acknowledgementLines += 1
        speak(phrase)
        return true
    }

    /// The user's spoken decision on the secretary; no model call.
    private func secretaryReply(_ command: VikSecretaryCommand) -> AsyncThrowingStream<String, Error> {
        let message = decideSecretary(command)
        return AsyncThrowingStream { $0.yield(message); $0.finish() }
    }

    private func decideSecretary(_ command: VikSecretaryCommand) -> String {
        clearSecretaryOffer(reason: command == .run ? "run" : "declined")
        switch command {
        case .decline:
            return "Хорошо, не запускаю."
        case .run:
            let refusal = runSecretary()
            log("[Vik] secretary_run started=\(refusal == nil)")
            return refusal ?? "Запускаю секретаря."
        }
    }

    /// Opens a Claude Code draft; the user's Enter there is the only start.
    private func codeTaskReply(_ task: String, note: String, source: URL) -> AsyncThrowingStream<String, Error> {
        let message = task.isEmpty ? "После слов «задача для кода» нет самой задачи."
            : isTextExchange && task == VikCodeTask.ideaInNote ? "После слова «идея» нет самой идеи."
            : openDraft(task: task, note: note, source: source)
        return AsyncThrowingStream { $0.yield(message); $0.finish() }
    }

    /// The one place a draft link is opened. Wimm never submits it.
    private func openDraft(task: String, note: String, source: URL) -> String {
        // A typed request has no note file behind it: no preface, no source.
        let prompt = isTextExchange ? VikCodeTask.typedPrompt(task: task)
            : VikCodeTask.prompt(task: task, note: note, source: StoragePaths.relativePath(for: source))
        let trimmedFolder = codeTaskFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = trimmedFolder.isEmpty ? nil : trimmedFolder
        guard let link = VikCodeTask.link(prompt: prompt, folder: folder) else {
            return "Задача слишком длинная для черновика. Она осталась в заметке."
        }
        let opened = openCodeTask(link)
        if opened { draftOpened = true }
        log("[Vik] code_task opened=\(opened) prompt_chars=\(prompt.count) folder=\(folder == nil ? "unset" : "set")")
        return opened ? "Открыла черновик в Claude Code. Проверь текст и нажми Enter."
                      : "Не удалось открыть Claude Code. Задача осталась в заметке."
    }

    /// The web queries the model made: kept in the saved exchange, so what left the
    /// Mac can be read afterwards. The queries themselves are not written to the log.
    private func searched(_ queries: [String], token: UUID) {
        guard serial == token else { return }
        log("[Vik] web_search queries=\(queries.count)")
        // One line per query: a line break inside one would hide its rest from the audit.
        actionLog.append("### web_search\n\n" + queries.map { "- " + $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
            .joined(separator: "\n"))
    }

    /// The model's action tools (`VikAction`) for one exchange, spoken or typed.
    private func actionTools(note: String, source: URL, token: UUID) -> [GeminiChatStream.Tool] {
        VikAction.allCases.map { action in
            GeminiChatStream.Tool(name: action.rawValue, description: action.summary,
                                  parametersJSON: action.parametersJSON) { [weak self] arguments in
                await self?.perform(action, arguments: arguments, note: note, source: source, token: token)
                    ?? "error: the exchange ended; nothing was done"
            }
        }
    }

    /// Same limits as the fixed phrases: the exchange must still own its note, private
    /// mode refuses, a pass needs the user's own yes, a draft is never submitted.
    private func perform(_ action: VikAction, arguments: String, note: String, source: URL, token: UUID) async -> String {
        guard serial == token, ownsCapture, isResponding, !isCheckIn, !isPrivate() else {
            return "error: the exchange ended; nothing was done"
        }
        let result: String
        switch action {
        case .offerSecretaryPass:
            showSecretaryOffer(VikSecretaryOffer(pending: 0, bytes: 0, at: Date()), spoken: true)
            result = "shown: the pass has NOT started. Buttons «Запустить» / «Не сейчас» are on screen after your reply; " +
                "it starts when the user presses «Запустить» or says «Алёна, да». Tell the user exactly that."
        case .openCodeDraft:
            if draftOpened { result = "error: a draft is already open for this request; do not open another" }
            else if let task = VikAction.draftTask(arguments: arguments) {
                result = openDraft(task: task, note: note, source: source)
            } else { result = "error: task required (the user's request in their words)" }
        case .finishRecording:
            if keepMicOpen || isTextExchange {
                // Open microphone: the note with the request is sent; close the one being recorded now.
                // Typed: the request is no note, so the recording under way is the one meant.
                if capture.isRecording, let file = capture.recordingURL {
                    let stopped = await capture.stop(ifUnchangedSince: capture.actionRevision, recordingURL: file,
                                                     silenceRevision: nil)
                    result = stopped ? "done: the recording is closed and saved; the microphone is off"
                                     : "error: the recording could not be closed right now; the user can press Stop"
                } else { result = "done: nothing is being recorded; the microphone is off" }
            } else {
                resumeAfterReply = false
                result = "done: the recording is closed and saved; the microphone stays off after your reply"
            }
        case .startWorkSession:
            if let task = VikAction.workTask(arguments: arguments) {
                startWorkSession(task: task, since: isTextExchange ? nil : FileStore.recordingDateFromFileName(source))
                result = "started: you are working together on this task. The notes the user dictates from now on are its log; " +
                    "you read it when they call you by name, and after five quiet minutes you may say one line. Tell them you are with them; " +
                    "if the task does not show when it is done and they have not said, ask that one short question instead."
            } else { result = "error: task required (what the user is going to do, in their words)" }
        case .delegateTask:
            if let command = VikAction.delegatedTask(arguments: arguments) {
                let message = tasks.handle(command, folder: codeTaskFolder)
                result = tasks.draft == nil ? "error: nothing was prepared. \(message)" :
                    "prepared: NOT started. \(message) It starts only when the user presses «Запустить» or says «Алёна, да» " +
                    "within five minutes; «Алёна, нет» drops it. Tell the user exactly that, with the folder name, and do not end with a question."
            } else { result = "error: task required (a complete instruction for the agent)" }
        case .finishWorkSession:
            if workSession == nil { result = "error: no work together is running; nothing to end" }
            else {
                endWorkSession(reason: "user_said")
                result = "done: working together is over; there will be no more check-ins. " +
                    "Say in one phrase, from the log, what is done and what is left, if anything"
            }
        }
        // A stop can suspend while the user dismisses this exchange and
        // starts another one. Never append its result to the next reply.
        guard serial == token else { return "error: the exchange ended" }
        log("[Vik] action=\(action.rawValue) result=\(result.prefix(40))")
        actionLog.append("### \(action.rawValue) \(arguments)\n\n\(result)")
        return result
    }

    private func contextTools(document: String, source: URL,
                              isAllowed: @escaping @Sendable () async -> Bool) -> VikContextTools {
        let library = self.library, queue = reviewQueue()
        return VikContextTools(document: document, source: source, isAllowed: isAllowed,
                               library: { await library?.load() },
                               reader: library?.reader(excluding: source),
                               reviewQueue: { queue.flatMap { try? String(contentsOf: $0, encoding: .utf8) } })
    }

    private func allowsContext(_ token: UUID) -> Bool {
        serial == token && ownsCapture && !isPrivate()
    }

    /// The document outline, open items and today's notes, read while the user is still speaking:
    /// after the final text preloading took 3–5 s of the 7–10 s to the first sound (2026-11-17).
    /// Local reads only, no model call; dropped when the draft or the exchange ends.
    private struct Prefetch {
        let id: UUID
        let file: URL
        let document: String
        let reader: VikContextTools
        let context: Task<String, Error>
        /// Started by typing in the panel, not by a spoken address.
        var typed = false
        var made = Date()
    }

    private func startPrefetch(file: URL, typed: Bool = false) {
        guard stream == nil, prefetch?.file != file || prefetch?.typed != typed || typed, !isPrivate() else { return }
        dropPrefetch()
        let id = UUID(), doc = document()
        let reader = contextTools(document: doc, source: file, isAllowed: { [weak self] in
            await self?.allowsPrefetch(id) ?? false
        })
        prefetch = Prefetch(id: id, file: file, document: doc, reader: reader,
                            context: Task { try await reader.preloaded() }, typed: typed)
    }

    /// Same limits as a turn's reads: the draft that asked, or the exchange that owns it.
    private func allowsPrefetch(_ id: UUID) -> Bool {
        guard let prefetch, prefetch.id == id, !isPrivate() else { return false }
        if prefetch.typed { return isTextExchange ? isResponding : phase == .idle || phase == .failed }
        if phase == .listening { return draftFile == prefetch.file }
        return isResponding && sourceFile == prefetch.file && ownsCapture
    }

    private func dropPrefetch() {
        prefetch?.context.cancel()
        prefetch = nil
    }

    func taskButton(_ command: VikTaskCommand) {
        guard enabled, !isPrivate() else { return }
        onNotice?(tasks.handle(command, folder: codeTaskFolder))
    }

    // A task draft that came through the phone relay (`PhoneTaskDraft`). Its text
    // is an outside assistant's: nothing here reaches a model, a phrase, a yes or
    // an action tool, and only the card's own «Запустить» starts it.

    @ObservationIgnored private var phoneDraftRead: Task<Void, Never>?

    /// Reads of the library take turns in the order they were asked for, so the
    /// list is never set from an older look at the folder than the one before.
    private func afterEarlierDraftReads(_ step: @escaping @MainActor @Sendable () async -> Void) async {
        let earlier = phoneDraftRead
        let read = Task { @MainActor in
            await earlier?.value
            await step()
        }
        phoneDraftRead = read
        await read.value
    }

    func phoneDraftButton(start id: UUID, shown: String) async {
        guard enabled, !isPrivate() else { return }
        let message = await tasks.startPhoneDraft(id, shown: shown, folder: codeTaskFolder)
        onNotice?(message)
    }

    /// «В корзину»: Studio's own delete of the note, so the other devices drop it too.
    @discardableResult
    func phoneDraftButton(trash id: UUID) async -> Bool {
        guard enabled, !isPrivate(), let file = tasks.phoneDrafts.first(where: { $0.id == id })?.file
        else { return false }
        let moved = await StudioNoteTrash.move(file)
        // Also when the note was already gone: its card must not stay.
        await rescanPhoneDrafts()
        return moved
    }

    /// Notes iCloud just delivered. A draft among them gets a card and one line of
    /// text: never spoken, and never the draft's own words.
    func phoneDraftsArrived(_ files: [URL]) async {
        guard !files.isEmpty else { return }
        await afterEarlierDraftReads { [weak self] in
            let items = await Task.detached(priority: .utility) { files.compactMap { PhoneTaskDraft.item(at: $0) } }.value
            guard let self, !items.isEmpty else { return }
            let shown = Set(self.tasks.shownPhoneDrafts.map(\.id))
            self.tasks.mergePhoneDrafts(items)
            guard self.enabled, !self.isPrivate(),
                  self.tasks.shownPhoneDrafts.contains(where: { !shown.contains($0.id) }) else { return }
            self.onNotice?("С телефона пришёл черновик поручения. Он ждёт в панели Алёны.")
        }
    }

    /// The scan replaces the list with what the library holds now.
    func rescanPhoneDrafts() async {
        await afterEarlierDraftReads { [weak self] in
            let items = await Task.detached(priority: .utility) { PhoneTaskDraft.waiting() }.value
            self?.tasks.setPhoneDrafts(items)
        }
    }

    var executionWorkspace: String { reviewQueue()?.standardizedFileURL.path ?? "" }
    func executionDocument() -> String { document() }

    /// An executor's words must never open the answer window or own the mic.
    private func announceTask(_ message: String) {
        invalidate()
        isTextExchange = true
        isTaskReply = true
        requestOrigin = .automatic
        sourceFile = nil
        request = "Поручение"
        answer = message
        errorMessage = nil
        savedReply = nil
        started = Date()
        phase = .speaking
        streamFinished = true
        updateWakeStandby()
        onNotice?("Отчёт в панели Алёны.")
        let token = serial
        voice.prepare()
        voice.onIdle = { [weak self] in
            guard let self, self.serial == token else { return }
            self.voiceBusy = false
            self.finishIfReady()
        }
        voice.onFailure = voice.onIdle
        speak(message)
        finishIfReady()
    }

    private func speak(_ sentence: String) {
        guard errorMessage == nil else { return }
        let spoken = Self.withoutCitations(sentence)
        guard !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if isTextExchange {
            // Typed: she speaks only while the user is quiet, never over speech or into a note.
            guard !textMuted else { return }
            guard userIsQuiet else { muteTextReply(reason: "not_quiet"); return }
        }
        voiceBusy = true
        queuedLines.append(sentence.trimmingCharacters(in: .whitespacesAndNewlines))
        voice.enqueue(sentence)
    }

    private func finishIfReady() {
        guard isResponding, streamFinished, !voiceBusy, ownsCapture,
              isTextExchange || keepMicOpen || (!capture.isRecording && !capture.isBusy) else { return }
        latency("playback_complete")
        logEnd("complete")
        phase = .idle
        spokenWords = nil
        dropPrefetch()
        // A check-in is nobody's exchange: its question stays a nudge, the next note is not sent.
        if !isCheckIn, !isTaskReply, Self.asksTheUser(answer) { waitForAnswer() }
        // Her own line is not his speech: the next check-in counts from it, the silence count stays.
        if workSession != nil { if isCheckIn { workPace.lastCheckIn = workClock() } else { workPace.heard(workClock()) } }
        let resume = resumeAfterReply
        resumeAfterReply = false
        let token = serial, revision = leaseRevision
        guard resume else { return }
        Task { [weak self] in
            guard let self, self.serial == token, self.enabled, !self.isPrivate(), self.ownsCapture else { return }
            self.isResumingCapture = true
            defer { self.isResumingCapture = false }
            await self.capture.start(ifUnchangedSince: revision)
        }
    }

    /// Same tools; each read is logged with the exchange's elapsed time, so a
    /// slow reply shows whether it waited on reads or on the model.
    private func timed(_ tools: [GeminiChatStream.Tool]) -> [GeminiChatStream.Tool] {
        tools.map { tool in
            GeminiChatStream.Tool(name: tool.name, description: tool.description,
                                  parametersJSON: tool.parametersJSON) { [weak self] args in
                await self?.latency("tool_\(tool.name)")
                // `tool_x_ms` is when the model asked, counted from the exchange's start;
                // `took_ms` is the read itself (the first was once read as the second).
                let began = Date()
                defer { log("[Vik] tool_\(tool.name)_took_ms=\(Int(Date().timeIntervalSince(began) * 1000))") }
                return try await tool.call(args)
            }
        }
    }

    private func logEnd(_ reason: String) {
        let elapsed = isResponding ? " after_ms=\(Int(Date().timeIntervalSince(started) * 1000))" : ""
        log("[Vik] reply_end reason=\(reason) phase=\(phase)\(elapsed) answer_chars=\(answer.count) voice_busy=\(voiceBusy)")
    }

    private func latency(_ stage: String) {
        log("[Vik] \(stage)_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
    }

    private func persist(note: String?, context: String) {
        let url = VikReplyLog.directory.appendingPathComponent("\(UUID().uuidString).md")
        let source = note == nil ? (isCheckIn ? VikWorkSession.checkInSource : VikReplyLog.typedSource)
            : sourceFile.map { StoragePaths.relativePath(for: $0) } ?? ""
        let text = VikReplyLog.text(date: Date(), source: source, request: request, answer: answer,
                                    note: note ?? (isCheckIn ? VikWorkSession.noCheckInNote : VikReplyLog.noTypedNote),
                                    context: context)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: .atomic)
            savedReply = url
        } catch { errorMessage = "Ответ не сохранён: \(error.localizedDescription)" }
        // Counts only: the queries and words stay in the saved exchange (`wimm-cli eval search-leaks`).
        if let audit = VikSearchAudit.audit(text) {
            log("[Vik] web_search_audit queries=\(audit.queries.count) suspect=\(audit.suspects.count) strong=\(audit.strongCount)")
        }
    }
}
