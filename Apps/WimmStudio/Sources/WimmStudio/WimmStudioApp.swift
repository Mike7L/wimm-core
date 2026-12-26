import AppKit
import WimmDocumentUI
import WimmDomain
import SwiftUI
import WimmInfrastructure
import WimmSecretary

@main
@MainActor enum StudioLauncher {
    static func main() {
        RustCore.current = StudioNoteWriter.core
        if DocumentProfile.enabled {
            do { try DocumentProfile.prepare() }
            catch { FileHandle.standardError.write(Data("Invalid document profile: \(error)\n".utf8)); return }
            let application = NSApplication.shared
            let delegate = StudioAppDelegate()
            application.delegate = delegate
            application.run()
        } else if StudioLaunchMode.current == .light {
            // No SwiftUI scene: the main window, its menus and their models are never built.
            let application = NSApplication.shared
            let delegate = StudioAppDelegate()
            application.delegate = delegate
            application.mainMenu = delegate.makeLightMenu()
            application.run()
        } else {
            WimmStudioApp.main()
        }
    }
}

struct WimmStudioApp: App {
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Wimm Studio", id: "personal-document") {
            Group { if !DocumentProfile.enabled { StudioMainView(
                panels: appDelegate.panels,
                documentModel: appDelegate.documentModel,
                capture: appDelegate.capture,
                recentNotes: appDelegate.recentNotes,
                vik: appDelegate.vik,
                cloudSync: appDelegate.cloudSync,
                onNoteSaved: { appDelegate.noteChanged([$0]) },
                onPrivateModeChanged: { appDelegate.privateModeChanged($0) },
                sleepPrevention: appDelegate.sleepPrevention
            )
            .frame(minWidth: 480, minHeight: 460) } }
        }
        .defaultSize(width: 1440, height: 880)
        .commands {
            StudioAppCommands(appDelegate: appDelegate)
        }
    }
}

/// Isolates `@Observable` menu state reads so `capture.isSending` / `isRecording` /
/// `vik` updates never invalidate `WimmStudioApp.body` or reconstruct `StudioMainView`.
private struct StudioAppCommands: Commands {
    let appDelegate: StudioAppDelegate

    var body: some Commands {
        CommandGroup(before: .toolbar) {
                ForEach(StudioPanel.allCases) { panel in
                    Toggle(panel.title, isOn: Binding(
                        get: { appDelegate.panels.isVisible(panel) },
                        set: { appDelegate.panels.setVisible(panel, $0) }
                    ))
                    .keyboardShortcut(KeyEquivalent(panel.shortcut), modifiers: [.command])
                }
                Divider()
            }
            CommandMenu("Studio") {
                Button(appDelegate.capture.isRecording ? "Stop Recording" : "Start Recording") {
                    appDelegate.capture.toggle()
                }
                .keyboardShortcut("w", modifiers: [.option])
                .disabled(appDelegate.capture.isBusy || appDelegate.capture.isSending)

                Button("Send and Keep Recording") {
                    Task { await appDelegate.capture.send() }
                }
                .keyboardShortcut("x", modifiers: [.option])
                .disabled(!appDelegate.capture.isRecording || appDelegate.capture.isSending)

                Toggle("Записывать звук компьютера", isOn: Binding(
                    get: { appDelegate.capture.recordsSystemAudio },
                    set: { appDelegate.capture.setRecordsSystemAudio($0) }
                ))

                Toggle("Только мой голос", isOn: Binding(
                    get: { appDelegate.capture.ownerVoiceOnly },
                    set: { appDelegate.capture.setOwnerVoiceOnly($0) }
                ))

                Button("Save Screenshot as Note") {
                    appDelegate.saveQuickNote { [try await QuickNotes.screenshot()] }
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(appDelegate.isSavingQuickNote)

                Button("Save Clipboard as Note") {
                    appDelegate.saveQuickNote { try QuickNotes.pasteClipboard() }
                }
                .keyboardShortcut("c", modifiers: [.option])
                .disabled(appDelegate.isSavingQuickNote)

                Button("Evening Journal") {
                    appDelegate.showEvening()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])

                Button("Friend Conversation") {
                    appDelegate.showFriend()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                Button("Angel and Demon") {
                    appDelegate.showShoulders()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Toggle("Алёна — обращение «Алёна»", isOn: Binding(
                    get: { appDelegate.vik.enabled },
                    set: { appDelegate.vik.enabled = $0 }
                ))
                Toggle("Алёна: я в наушниках — не выключать микрофон", isOn: Binding(
                    get: { appDelegate.vik.keepMicOpen },
                    set: { appDelegate.vik.keepMicOpen = $0 }
                ))
                Toggle("Алёна: слышать имя и без записи (микрофон всегда включён)", isOn: Binding(
                    get: { appDelegate.vik.listensWithoutRecording },
                    set: { appDelegate.vik.listensWithoutRecording = $0 }
                ))
                TTSVoicePicker("Голос Алёны", selection: Binding(
                    get: { VikVoice.selectedVoice },
                    set: {
                        VikVoice.selectedVoice = $0
                        appDelegate.vik.prepareVoice()
                    }
                ), defaultChoice: .tera(.defaultVoice), defersSystemVoices: true)
                Button("Остановить ответ Алёны") { appDelegate.vik.cancel() }
                    .disabled(!appDelegate.vik.isResponding && appDelegate.vik.phase != .listening)

                Picker("Angel and Demon Style", selection: Binding(
                    get: { ShouldersStyle.current },
                    set: { ShouldersStyle.current = $0 }
                )) {
                    ForEach(ShouldersStyle.allCases) { Text($0.title).tag($0) }
                }

                Picker("Angel and Demon Thinking", selection: Binding(
                    get: { ChatThinking.current(for: .shoulders) },
                    set: { ChatThinking.set($0, for: .shoulders) }
                )) {
                    ForEach(ChatThinking.allCases) { Text($0.title).tag($0) }
                }

                Menu("Angel and Demon Voices") {
                    TTSVoicePicker("Голос Ангела", selection: Binding(
                        get: { ShoulderSpeaker.angel.selectedVoiceID },
                        set: { UserDefaults.standard.set($0, forKey: ShoulderSpeaker.angelVoiceKey) }
                    ), defaultChoice: ShoulderSpeaker.angel.defaultVoiceChoice, defersSystemVoices: true)

                    TTSVoicePicker("Голос Демона", selection: Binding(
                        get: { ShoulderSpeaker.demon.selectedVoiceID },
                        set: { UserDefaults.standard.set($0, forKey: ShoulderSpeaker.demonVoiceKey) }
                    ), defaultChoice: ShoulderSpeaker.demon.defaultVoiceChoice, defersSystemVoices: true)

                    Divider()

                    Toggle("Auto-Start Recording After Their Turn", isOn: Binding(
                        get: { UserDefaults.standard.object(forKey: ShoulderSpeaker.autoRecordAfterTurnKey) as? Bool ?? true },
                        set: { UserDefaults.standard.set($0, forKey: ShoulderSpeaker.autoRecordAfterTurnKey) }
                    ))
                }

                Button("Rebuild Angel and Demon Dossier") {
                    appDelegate.rebuildShouldersDossier()
                }

                Button("Настройки…") {
                    ModelsWindow.show(secretary: appDelegate.documentModel.secretary, vik: appDelegate.vik,
                                      capture: appDelegate.capture)
                }
                .keyboardShortcut(",", modifiers: [.command])

                Divider()

                // Kill switch: while on, every cloud request refuses (LLMTransport).
                Toggle("Приватный режим — ничего в облако", isOn: Binding(
                    get: { PrivateMode.isEnabled },
                    set: {
                        appDelegate.panels.setPrivateMode($0)
                        appDelegate.privateModeChanged(PrivateMode.isEnabled)
                    }
                ))

                Toggle("Не давать Mac засыпать", isOn: Binding(
                    get: { appDelegate.sleepPrevention.isEnabled },
                    set: { appDelegate.sleepPrevention.isEnabled = $0 }
                ))

                Button(appDelegate.cloudSync?.isAvailable == false ? "Sync Unavailable (no CloudKit entitlement)" : "Sync Now") {
                    Task { await appDelegate.cloudSync?.syncRequested() }
                }
                .disabled(appDelegate.cloudSync?.isAvailable != true)

                Menu("Зеркала") {
                    ForEach(appDelegate.mirrors.summary(), id: \.self) { Text($0) }
                    Divider()
                    Button("Доставить сейчас") { appDelegate.mirrors.deliver() }
                        .disabled(appDelegate.mirrors.hosts.isEmpty || appDelegate.mirrors.isRunning)
                }

                Toggle("Import Codex and Claude Sessions", isOn: Binding(
                    get: { appDelegate.importsAgentSessions },
                    set: { appDelegate.importsAgentSessions = $0 }
                ))

                Button("Toggle Responsive HUD") {
                    appDelegate.toggleHUD()
                }
                .keyboardShortcut("h", modifiers: [.option])

                Menu("HUD Island") {
                    Toggle("Attach to Screen Edge", isOn: Binding(
                        get: { appDelegate.isHUDIsland },
                        set: { appDelegate.setHUDIsland($0) }
                    ))
                    ForEach(HUDIslandEdge.allCases) { edge in
                        Button(edge.title) { appDelegate.setHUDIslandEdge(edge) }
                            .disabled(!appDelegate.isHUDIsland)
                    }
                }

                Button("Light Mode (HUD Only)") {
                    appDelegate.switchMode(to: .light)
                }

                Button("Open Markdown Document…") {
                    appDelegate.documentModel.choose()
                }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(appDelegate.documentModel.secretary.isRunning || appDelegate.documentModel.isEditing)

                Button("Reload Document") {
                    Task { await appDelegate.documentModel.load() }
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(appDelegate.documentModel.secretary.isRunning || appDelegate.documentModel.isEditing)
            }
        }
}

@MainActor
@Observable
final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    /// A light Studio has no list and keeps only the newest notes.
    /// (`mode` is declared below, so the static is read directly; a document-profile
    /// run measures the whole library.) First of all, so that the notes are read
    /// while the rest is built.
    let recentNotes: RecentNotes = {
        let notes = RecentNotes(keep: StudioLaunchMode.current == .light && !DocumentProfile.enabled ? .newest : .all)
        if !DocumentProfile.enabled, !StoragePaths.isTestProcess { notes.listEarly() }
        return notes
    }()
    let capture = CaptureSession()
    let documentModel = DocumentModel(url: DocumentProfile.enabled ? DocumentProfile.documentURL : nil)
    let panels = StudioWindowModel()
    let sleepPrevention = SleepPrevention()
    private var hudPanel: ResponsiveHUDPanel?
    private let webLauncher = StudioWebLauncher()
    private let saveConfirmation = StudioSaveConfirmation()
    private let eveningPresenter = EveningPresenter()
    private let friendPresenter = FriendPresenter()
    private let textInsertion = StudioTextInsertion()
    /// Light: the HUD and capture only (`StudioLaunchMode`). Алёна, the document window
    /// and the voices are never started in this process.
    let mode = StudioLaunchMode.current
    private var isLight: Bool { mode == .light }
    /// Never touches the lazy `vik` in a light Studio.
    private var loadedVik: VikAssistant? { isLight ? nil : vik }
    /// The user's word that cues cannot reach the microphone; Алёна owns the setting.
    private var headphones: Bool {
        loadedVik?.keepMicOpen ?? UserDefaults.standard.bool(forKey: VikAssistant.keepMicOpenKey)
    }
    @ObservationIgnored private var isSwitchingMode = false
    /// One ⌥V at a time: a second press while the local run is awaited would insert twice.
    private var isInsertPending = false
    @ObservationIgnored private(set) lazy var vik = VikAssistant(
        capture: capture, voice: VikVoice(),
        document: { [weak self] in self?.documentModel.textForReading() ?? "" },
        documentFile: { [weak self] in self?.documentModel.fileURL },
        preferences: .standard,
        // nil = started. Unwrap self first: `self?.f() ?? x` would turn that success into x.
        runSecretary: { [weak self] in
            guard let self else { return "Секретарь недоступен." }
            return self.startSecretaryPassFromVoice()
        },
        reviewQueue: { [weak self] in
            (self?.documentModel.fileURL).flatMap { try? SecretaryWorkspace(document: $0) }?
                .root.appendingPathComponent("secretary/review_queue.md")
        }
    )
    @ObservationIgnored private var secretaryOfferTask: Task<Void, Never>?
    /// Backlog size at the last question, and the run that was latest then: a new run
    /// or a backlog below one packet allows the next question.
    @ObservationIgnored private var secretaryOfferedBytes: Int?
    @ObservationIgnored private var secretaryOfferedAfterRun: Date?
    @ObservationIgnored private var vikFailureShown = false
    @ObservationIgnored private var cueTracker = HUDCueTracker()
    @ObservationIgnored private var hotKeyTokens: [HotKeyCenter.Token] = []
    @ObservationIgnored private var captureCommandObserver: NSObjectProtocol?
    /// Trash requests an agent left at the user's word (`wimm notes trash`).
    @ObservationIgnored private lazy var trashRequests = StudioTrashRequests(
        onTrashed: { [weak self] in self?.recentNotes.reload() })
    /// Delivery to and from the always-online mirrors (`sync/mirror/hosts.json`).
    let mirrors = StudioMirrorDelivery()
    @ObservationIgnored private lazy var mirrorMenu = MirrorMenu(delivery: mirrors)
    /// Reads the web panel's angel-and-demon lines aloud (the model loads here when the
    /// panel starts or first asks). Lazy: its player builds an audio engine graph that a
    /// light Studio never needs.
    @ObservationIgnored private lazy var externalShoulderVoice = ExternalShoulderVoice()
    /// Only a started voice is stopped, so a light Studio never constructs it.
    @ObservationIgnored private var externalShoulderVoiceStarted = false
    private(set) var isSavingQuickNote = false
    /// Created after launch, never while the scene graph is being built: the
    /// 2026-10-31 build crashed in `CKContainer(identifier:)` when this was
    /// first touched from the menu's body, inside `runApp`. Wimm creates its
    /// service well after launch too. Nil in a document-profile run.
    private(set) var cloudSync: StudioCloudSync?
    @ObservationIgnored private let catchUps = StudioCatchUps()
    @ObservationIgnored private var menuTrackingObserver: NSObjectProtocol?
    var importsAgentSessions = UserDefaults.standard.object(forKey: "studioImportsAgentSessions") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(importsAgentSessions, forKey: "studioImportsAgentSessions")
        }
    }

    private struct ExternalShouldersContext: Decodable {
        var conversationId: String?
        var conversationFile: String?
        var doc: String?
        var section: String?
        var heading: String?
        var quote: String?
        var prompt: String?
        var updatedAt: TimeInterval?
    }

    private func applyExternalShouldersContextIfFresh(to recordingURL: URL) {
        let contextURL = StoragePaths.baseDirectory()
            .appendingPathComponent("Conversation", isDirectory: true)
            .appendingPathComponent("active_shoulders_context.json")
        guard let data = try? Data(contentsOf: contextURL),
              let ctx = try? JSONDecoder().decode(ExternalShouldersContext.self, from: data) else {
            return
        }
        // Only link if the web conversation context was updated recently (within the last 20 minutes).
        if let updatedAt = ctx.updatedAt {
            let ageSeconds = Date().timeIntervalSince1970 - (updatedAt > 10_000_000_000 ? updatedAt / 1000.0 : updatedAt)
            if ageSeconds > 1200 { return }
        }
        try? NoteChange.linkConversation(
            of: recordingURL,
            source: "shoulders-conversation",
            doc: ctx.doc,
            section: ctx.section,
            heading: ctx.heading,
            conversationId: ctx.conversationId,
            conversationFile: ctx.conversationFile,
            prompt: ctx.prompt
        )
    }

    @objc private func requestUpdate(_ note: Notification) {
        guard let token = note.object as? String, UUID(uuidString: token) != nil,
              let expires = note.userInfo?["expires"] as? Double,
              expires > Date().timeIntervalSince1970 else { return }

        let ready = !isSwitchingMode && !EveningVoiceRecorder.hasActiveAnswer && capture.prepareForUpdate()
        if ready { EveningVoiceRecorder.exitingForUpdate = true }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(note.name.rawValue + ".reply"), object: token,
            userInfo: ["status": ready ? "ready" : "busy"], deliverImmediately: true)
        guard ready else { return }
        NSApp.terminate(nil)
    }

    private func registerExternalCaptureCommandObserver() {
        captureCommandObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.micha.wimm.studio.captureCommand"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let action = (note.userInfo?["action"] as? String) ?? (note.object as? String) ?? ""
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch action {
                case "start":
                    if !self.capture.isRecording && !self.capture.isBusy && !self.capture.isSending {
                        await self.capture.start()
                    }
                case "stop":
                    if self.capture.isRecording && !self.capture.isBusy {
                        await self.capture.stop()
                    }
                case "toggle":
                    if !self.capture.isBusy && !self.capture.isSending {
                        self.capture.toggle()
                    }
                case "alyona":
                    // «Алёна» said to Siri: the Shortcuts command posts this, the next note is the question.
                    await self.loadedVik?.listenForQuestion()
                default:
                    break
                }
            }
        }
    }

    /// Алёна's phase lives in the bottom banner, so an exchange never opens the HUD
    /// over the user's work; the full reply waits in the HUD. While her panel is on
    /// screen the panel shows it all (the dictated question in its input field), and
    /// the banner would only cover it.
    private func trackVikBanner() {
        withObservationTracking {
            saveConfirmation.setStatus(panels.alyonaOnScreen ? nil : vik.banner)
            let failed = vik.phase == .failed
            if failed, !vikFailureShown {
                saveConfirmation.show(message: "Алёна не ответила", systemImage: "exclamationmark.triangle.fill",
                                      duration: .seconds(5))
            }
            vikFailureShown = failed
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackVikBanner() }
        }
    }

    func privateModeChanged(_ enabled: Bool) {
        if enabled { loadedVik?.tasks.suspend() }
        playCue(enabled ? .lockOn : .lockOff)
    }

    /// Headphones mode (`keepMicOpen`) is the user's word that cues cannot reach the microphone.
    func playCue(_ cue: HUDSound.Cue) {
        HUDSound.play(cue, recording: capture.isRecording, headphones: headphones)
    }

    private func trackSoundCues() {
        withObservationTracking {
            let snapshot = HUDCueTracker.Snapshot(
                recording: capture.isRecording, sendCount: capture.sendCount,
                inputTrouble: capture.inputTrouble, vik: loadedVik?.phase ?? .idle, headphones: headphones)
            cueTracker.cues(for: snapshot).forEach(playCue)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackSoundCues() }
        }
    }

    private func startSecretaryPassFromVoice() -> String? {
        let model = documentModel
        guard model.hasSecretaryWorkspace else { return "Документ не в рабочей папке секретаря." }
        guard !model.secretary.isRunning else { return "Секретарь уже работает." }
        guard !model.isEditing else { return "Документ сейчас редактируется, секретаря не запускаю." }
        model.runSecretary(.pass)
        return nil
    }

    /// Every few minutes: when the notes waiting for a pass fill one packet, Алёна asks
    /// whether to start the secretary. Local reads only; never starts a run itself.
    private func monitorSecretaryBacklog() {
        guard !StoragePaths.isTestProcess, secretaryOfferTask == nil else { return }
        secretaryOfferTask = Task(priority: .utility) { [weak self] in
            // The first check waits a whole interval too: the scan lists the library and
            // reads changed notes, and the offer is not urgent in the first minute.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5 * 60)) } catch { return }
                await self?.checkSecretaryBacklog()
            }
        }
    }

    private func checkSecretaryBacklog() async {
        let model = documentModel
        guard vik.enabled, !PrivateMode.isEnabled, model.hasSecretaryWorkspace,
              !model.secretary.isRunning, !model.isEditing,
              let document = model.fileURL, let core = StudioNoteWriter.core else { return }
        if secretaryOfferedAfterRun != model.secretary.startedAt { secretaryOfferedBytes = nil }
        let counted = await Task.detached(priority: .utility) { try? SecretaryPassPlanner.scan(document: document, core: core) }.value
        guard let scan = counted else { return }
        let packetBytes = SecretaryPacketSettings.normalize(model.secretary.packetSourceKB) * 1000
        if scan.pendingBytes < packetBytes { secretaryOfferedBytes = nil }
        guard (try? VikSecretaryOffer.isDue(pending: scan.pending, bytes: scan.pendingBytes, packetBytes: packetBytes,
                                            lastOfferedBytes: secretaryOfferedBytes)) == true,
              !model.secretary.isRunning, !PrivateMode.isEnabled,
              vik.offerSecretary(pending: scan.pending, bytes: scan.pendingBytes) else { return }
        secretaryOfferedBytes = scan.pendingBytes
        secretaryOfferedAfterRun = model.secretary.startedAt
    }

    /// A note was created or edited here: refresh the library and queue it for the iPhone.
    func noteChanged(_ files: [URL]) {
        recentNotes.reload(changedFiles: files)
        NotificationCenter.default.post(name: .studioNoteChanged, object: files)
        // Before sync starts, a full pass picks up never-synced notes anyway.
        for file in files { cloudSync?.noteChanged(file) }
    }

    func saveQuickNote(_ make: @escaping @MainActor () async throws -> [URL]) {
        guard !isSavingQuickNote else { return }
        isSavingQuickNote = true
        saveConfirmation.dismiss()
        Task { @MainActor in
            defer { isSavingQuickNote = false }
            do {
                let files = try await make()
                capture.errorMessage = nil
                noteChanged(files)
                catchUps.images.recognize(files)
                if !files.isEmpty {
                    saveConfirmation.show(count: files.count)
                    playCue(.saved)
                }
            } catch {
                capture.errorMessage = error.localizedDescription
                showHUD()
            }
        }
    }

    /// CloudKit's silent push: another device changed a note.
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        log("[CloudSync] push received")
        Task { @MainActor in await self.cloudSync?.pushReceived() }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        log("[CloudSync] push registration ok")
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        log("[CloudSync] push registration failed: \(error.localizedDescription)")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        StudioKeyWindowRepair.install()
        // Capture first. A key pressed while the rest of launch runs used to go to the
        // frontmost app: the hotkeys were registered last. Now the system queues it, and
        // the handler runs after this method has returned, when the cues, the capture
        // callbacks and (full mode) Алёна exist: nothing is built inside a handler.
        // A document-profile run takes no hotkeys from the Studio beside it.
        if !DocumentProfile.enabled {
            registerHotKeys()
            if !StoragePaths.isTestProcess { registerAirPodsPress() }
            registerExternalCaptureCommandObserver()
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(requestUpdate(_:)),
                name: Notification.Name("com.micha.wimm.studio.update.\(ProcessInfo.processInfo.processIdentifier)"),
                object: nil, suspensionBehavior: .deliverImmediately)
        }
        HUDSound.preload()
        capture.onRecordingStarting = { [weak self] in
            guard let self else { return }
            self.playCue(HUDCueTracker.startCue(vikResuming: self.loadedVik?.isResumingCapture ?? false))
        }
        capture.onRecordingChanged = { [weak self] recording in
            guard let self, !recording else { return }
            self.playCue(HUDCueTracker.stopCue(vik: self.loadedVik?.phase ?? .idle, headphones: self.headphones))
        }
        trackSoundCues()

        // Without Алёна the silence event and ⌥X simply send the note.
        if !isLight {
            capture.onUserAction = { [weak self] in self?.vik.captureWillAct($0) }
            capture.onSilenceDetected = { [weak self] in self?.vik.silenceDetected(revision: $0) ?? false }
            capture.onSendRequested = { [weak self] in self?.vik.silenceDetected() ?? false }
            capture.onLiveFinalized = { [weak self] file, revision, result in
                self?.vik.liveFinalized(file, revision: revision, result: result)
            }
            capture.onWakeNoteClosing = { [weak self] in self?.vik.wakeNoteClosing() }
        }

        capture.onCommentPosted = { [weak self] url in
            guard let self, self.documentModel.fileURL?.standardizedFileURL == url.standardizedFileURL else { return }
            Task { await self.documentModel.reloadComments(force: true) }
        }
        capture.onNoteSaved = { [weak self] file in
            self?.noteChanged([file])
        }
        capture.onNoteTranscribed = { [weak self] file, text in
            guard let self else { return }
            self.applyExternalShouldersContextIfFresh(to: file)
            self.friendPresenter.noteTranscribed(file, text: text)
        }
        capture.onTranscriptMissing = { [weak self] file in
            self?.catchUps.transcripts.transcriptMissing(file)
        }
        catchUps.transcripts.onNoteTranscribed = { [weak self] file in
            self?.noteChanged([file])
        }
        catchUps.images.onNoteRecognized = { [weak self] file in
            self?.noteChanged([file])
        }
        documentModel.onNoteCreated = { [weak self] file in
            self?.noteChanged([file])
        }

        if DocumentProfile.enabled {
            for window in NSApp.windows { window.orderOut(nil) }
            DocumentProfile.run(app: "WimmStudio", loadLibrary: {
                self.recentNotes.reload()
                await self.recentNotes.waitUntilLoaded()
                return ["notes": self.recentNotes.allNotes.count,
                        "timeline_title_utf8_bytes": self.recentNotes.allNotes.reduce(0) { $0 + $1.studioTitle.utf8.count },
                        "hud_notes": self.recentNotes.notes.count]
            }, makeDocument: {
                AnyView(StudioDocumentView(model: self.documentModel, capture: self.capture, recentNotes: self.recentNotes,
                                           panels: self.panels))
            })
            return
        }
        if !StoragePaths.isTestProcess {
            // Live text first, the voice second: both compile for the Neural Engine, and a
            // parallel voice warm-up once kept the live transcriber from loading (2026-11-16).
            // The gate is set before anything asks for the voice.
            // The owner voice model is small and gates a pressed button, so it loads before
            // Parakeet's long warm-up takes the local-inference queue (2026-12-01).
            let ownerVoiceWarmup = capture.warmOwnerVoice()
            catchUps.liveTextPreloadRunning = true
            let parakeetPreload = Task(priority: .utility) { [weak self] in
                defer { self?.catchUps.liveTextPreloadRunning = false }
                await ownerVoiceWarmup?.value
                let started = Date()
                do {
                    try await ParakeetTranscriptionAdapter.preload(onlyIfInstalled: true)
                    log(String(format: "[Capture] Parakeet preload finished in %.1fs", Date().timeIntervalSince(started)))
                } catch {
                    log("[Capture] Parakeet preload failed: \(error.localizedDescription)")
                }
            }
            // During non-stop capture the preload waits behind live sessions; the model the
            // live transcriber loaded is just as good a signal.
            // Nothing speaks in a light Studio, so no voice is loaded.
            if !isLight {
                TeraSpeech.shared.loadAfter {
                    await WarmupOrder.wait(for: { await parakeetPreload.value },
                                           orUntil: { await ParakeetTranscriptionAdapter.isLoaded() })
                }
            }
        }
        if !isLight {
            trackVikBanner()
            vik.onNotice = { [weak self] in self?.saveConfirmation.show(message: "Алёна: \($0)", systemImage: "tray.full") }
            vik.startMonitoring()
            // Task drafts from the phone relay that arrived while Studio was closed
            // (`PhoneTaskDraft`); later ones come through `onDownloaded`. After the
            // launch rush: the scan lists the library folder.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                await self?.loadedVik?.rescanPhoneDrafts()
            }
            monitorSecretaryBacklog()
        }
        // Left by a Studio that kept the list on the disk.
        if !StoragePaths.isTestProcess {
            let kept = StoragePaths.baseDirectory().appendingPathComponent("Cache/StudioLibrary/projection.bin", isDirectory: false)
            try? FileManager.default.removeItem(at: kept)
        }
        recentNotes.reload()
        let pendingNote = StudioLaunchMode.takePendingNote()
        if !isLight, let pendingNote { openHUDNote(pendingNote) }
        if !StoragePaths.isTestProcess, !isLight {
            externalShoulderVoiceStarted = true
            externalShoulderVoice.start()
            webLauncher.onPanelStarting = { [weak self] in self?.externalShoulderVoice.panelStarting() }
            // The menu's voice pickers list the Apple voices from the first time the menu
            // bar is opened, not from launch (`TTSVoicePicker.defersSystemVoices`).
            menuTrackingObserver = NotificationCenter.default.addObserver(
                forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
            ) { note in
                MainActor.assumeIsolated {
                    guard (note.object as? NSMenu) === NSApp.mainMenu else { return }
                    SystemVoiceCatalog.shared.voices(languagePrefix: "ru")
                }
            }
        }
        showHUD()
        catchUps.start(capture: capture, importsEnabled: { [weak self] in self?.importsAgentSessions == true },
                       onImported: { [weak self] in self?.noteChanged($0) })
        // One run-loop turn later, so launch has fully finished before CloudKit is touched.
        DispatchQueue.main.async { [weak self] in self?.startCloudSync() }
    }

    private func startCloudSync() {
        if !DocumentProfile.enabled && !StoragePaths.isTestProcess {
            trashRequests.start()
            mirrors.onAlarm = { [weak self] in self?.capture.errorMessage = $0 }
            mirrors.start()
        }
        let sync = StudioCloudSync(
            onRemoteChanges: { [weak self] in
                self?.recentNotes.reload()
                // A draft trashed on another device loses its card.
                if let vik = self?.loadedVik, !vik.tasks.phoneDrafts.isEmpty { Task { await vik.rescanPhoneDrafts() } }
            },
            onDownloaded: { [weak self] files in
                self?.catchUps.transcripts.synced(files)
                // A light Studio shows no card: the draft waits in its note.
                let notes = files.filter { $0.pathExtension.lowercased() == "md" }
                if !notes.isEmpty { Task { [weak self] in await self?.loadedVik?.phoneDraftsArrived(notes) } }
            },
            tracksCloudStates: !isLight)
        cloudSync = sync
        if sync.isAvailable {
            // A phone that runs secretary passes itself works on a copy of this Mac's
            // workspace and hands its result back (docs/Secretary_On_iPhone.md).
            if let secretarySync = SecretaryWorkspaceSync.live(role: .mac(document: { PersonalDocumentLocation.current() }), core: StudioNoteWriter.core) {
                CloudRecordingSyncService.addSyncCompanion { await secretarySync.syncNow() }
            }
            sync.start()
            sync.subscribeToPushes()
        } else if capture.errorMessage == nil {
            capture.errorMessage = "Синк с iPhone выключен: у этой сборки нет прав CloudKit (нужен профиль com.micha.wimm.macos, см. scripts/make_studio.sh)."
        }
    }

    private func registerHotKeys() {
        let bindings: [(UInt32, String, () -> Void)] = [
            (HotKeyCenter.KeyCode.ansiW, "⌥W", { [weak self] in
                guard let self, !self.capture.isBusy, !self.capture.isSending else { return }
                self.capture.toggle()
            }),
            (HotKeyCenter.KeyCode.ansiC, "⌥C", { [weak self] in
                self?.saveQuickNote { try QuickNotes.pasteClipboard() }
            }),
            (HotKeyCenter.KeyCode.ansiX, "⌥X", { [weak self] in
                Task { @MainActor [weak self] in await self?.capture.send() }
            }),
            (HotKeyCenter.KeyCode.ansiH, "⌥H", { [weak self] in self?.toggleHUD() }),
            (HotKeyCenter.KeyCode.ansiV, "⌥V", { [weak self] in self?.insertIntoOtherApp() }),
        ]
        var unavailable: [String] = []
        for (code, label, action) in bindings {
            if let token = HotKeyCenter.shared.register(keyCode: code, flags: [.option], handler: action) {
                hotKeyTokens.append(token)
            } else {
                unavailable.append(label)
            }
        }
        if !unavailable.isEmpty {
            capture.errorMessage = "Глобальные клавиши заняты: \(unavailable.joined(separator: ", ")). Закройте Wimm или другое приложение, использующее их, и перезапустите Studio."
        }
    }

    /// AirPods stem press: send while recording (⌥X), start when idle (⌥W).
    private func registerAirPodsPress() {
        AirPodsCaptureGesture.install { [weak self] in
            guard let self, !self.capture.isBusy, !self.capture.isSending else { return }
            switch self.capture.phase {
            case .recording:
                log("[Capture] AirPods press → send")
                Task { @MainActor [weak self] in await self?.capture.send() }
            case .idle:
                log("[Capture] AirPods press → start")
                self.capture.toggle()
            case .starting, .finishing:
                break
            }
        }
    }

    /// ⌥V into the app the user came from. While recording with live words it closes the
    /// note as ⌥X does (the microphone rolls into a new note) and inserts that note's local
    /// run once it lands. With no live words it is the stopped recording's stored text,
    /// else the newest note.
    private func insertIntoOtherApp() {
        guard !isInsertPending else { return }
        let active = capture.phase != .idle
        let url = capture.recordingURL
        let newestNote = recentNotes.notes.last { $0.insertableText != nil }
        let newest = newestNote?.insertableText
        // A stopped recording's text still on screen is older than a note synced in since.
        let stale = !active && !StudioTextInsertion.stoppedRecordingIsNewest(
            stoppedAt: url.flatMap(FileStore.recordingDateFromFileName), newestNoteAt: newestNote?.date)
        let live = stale ? "" : capture.liveText
        let hasLive = !live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        isInsertPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isInsertPending = false }
            var stored: String?
            var closed = false, landed = false
            if self.capture.phase == .recording, hasLive, let url, !self.capture.isSending {
                await self.capture.send()
                // Vik may take the send over; then the note is still open and only live text exists.
                if self.capture.recordingURL != url {
                    closed = true
                    self.saveConfirmation.show(message: "Заметка закрыта — жду локальную расшифровку…",
                                               systemImage: "hourglass", duration: .seconds(35))
                    (stored, landed) = await StudioTextInsertion.awaitLocalRun(of: url)
                }
            } else if !active, hasLive, let url {
                // The live text stays on screen after a stop; the sidecar is read fresh so a
                // finished local run wins over it without waiting for the note list.
                stored = await StudioTextInsertion.stored(url)?.pastedText
            }
            guard let text = StudioTextInsertion.text(isCapturing: active && !closed, live: live, stored: stored, newest: newest) else {
                self.capture.errorMessage = self.recentNotes.errorMessage ?? "Нет текста для вставки."
                self.saveConfirmation.show(message: "Нет текста для вставки", systemImage: "exclamationmark.triangle.fill")
                return
            }
            let reached = await self.textInsertion.insert(text)
            self.capture.errorMessage = reached ? nil : "Текст скопирован — нажмите ⌘V (нужен доступ к Accessibility)."
            self.saveConfirmation.show(
                message: StudioTextInsertion.receipt(closedNote: closed, localLanded: landed, hadLive: hasLive, reachedApp: reached),
                systemImage: reached ? "checkmark.circle.fill" : "doc.on.clipboard")
        }
    }

    private func releaseHotKeys() {
        hotKeyTokens.forEach { HotKeyCenter.shared.unregister($0) }
        hotKeyTokens.removeAll()
    }

    /// Light ↔ full: the other mode is a new process. The hotkeys and the sync ledger are
    /// let go first; a recording is never cut for it.
    func switchMode(to target: StudioLaunchMode, openNote: URL? = nil) {
        guard target != mode, !isSwitchingMode else { return }
        guard capture.phase == .idle, !capture.isSending else {
            capture.errorMessage = "Идёт запись: остановите её (⌥W), затем откройте снова."
            showHUD()
            return
        }
        isSwitchingMode = true
        StudioLaunchMode.store(target, openNote: openNote)
        releaseHotKeys()
        cloudSync?.stop()
        trashRequests.stop()
        mirrors.stop()
        StudioLaunchMode.launchAnotherInstance { [weak self] launched in
            guard let self else { return }
            if launched {
                NSApp.terminate(nil)
                return
            }
            StudioLaunchMode.store(self.mode, openNote: nil)
            self.registerHotKeys()
            self.cloudSync?.start()
            if !DocumentProfile.enabled && !StoragePaths.isTestProcess {
                self.trashRequests.start()
                self.mirrors.start()
            }
            self.isSwitchingMode = false
            self.capture.errorMessage = "Не удалось перезапустить Studio в другом режиме."
            self.showHUD()
        }
    }

    /// A light Studio has no SwiftUI scene, hence no menus of its own.
    func makeLightMenu() -> NSMenu {
        func item(_ title: String, _ action: Selector, key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command],
                  target: AnyObject?) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            return item
        }
        let app = NSMenu()
        app.addItem(item("Open Full Studio", #selector(lightOpenStudio), key: "o", target: self))
        app.addItem(item("Разрешения…", #selector(lightShowPermissions), key: ",", target: self))
        app.addItem(.separator())
        app.addItem(item("Show / Hide HUD", #selector(lightToggleHUD), key: "h", [.option], target: self))
        app.addItem(item("Save Screenshot as Note", #selector(lightSaveScreenshot), key: "s", [.command, .option], target: self))
        app.addItem(item("Save Clipboard as Note", #selector(lightSaveClipboard), key: "c", [.option], target: self))
        let keepAwake = item("Не давать Mac засыпать", #selector(lightToggleKeepAwake(_:)), target: self)
        keepAwake.state = sleepPrevention.isEnabled ? .on : .off
        app.addItem(keepAwake)
        let mirrorsItem = NSMenuItem(title: "Зеркала", action: nil, keyEquivalent: "")
        mirrorsItem.submenu = mirrorMenu.menu
        app.addItem(mirrorsItem)
        app.addItem(.separator())
        app.addItem(item("Quit Wimm Studio", #selector(NSApplication.terminate(_:)), key: "q", target: nil))
        let edit = NSMenu(title: "Edit")
        edit.addItem(item("Copy", #selector(NSText.copy(_:)), key: "c", target: nil))
        edit.addItem(item("Select All", #selector(NSText.selectAll(_:)), key: "a", target: nil))
        let main = NSMenu()
        for menu in [app, edit] {
            let holder = NSMenuItem()
            holder.submenu = menu
            main.addItem(holder)
        }
        return main
    }

    @objc private func lightOpenStudio() { switchMode(to: .full) }
    @objc private func lightShowPermissions() { StudioPermissionsWindow.show() }
    @objc private func lightToggleHUD() { toggleHUD() }
    @objc private func lightSaveScreenshot() { saveQuickNote { [try await QuickNotes.screenshot()] } }
    @objc private func lightSaveClipboard() { saveQuickNote { try QuickNotes.pasteClipboard() } }
    @objc private func lightToggleKeepAwake(_ sender: NSMenuItem) {
        sleepPrevention.isEnabled.toggle()
        sender.state = sleepPrevention.isEnabled ? .on : .off
    }

    func applicationWillTerminate(_ notification: Notification) {
        sleepPrevention.shutdown()
        loadedVik?.shutdown()
        secretaryOfferTask?.cancel()
        catchUps.stop()
        capture.finishForTermination()
        cloudSync?.stop()
        trashRequests.stop()
        mirrors.stop()
        if externalShoulderVoiceStarted { externalShoulderVoice.stop() }
        if let obs = captureCommandObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            captureCommandObserver = nil
        }
        if let menuTrackingObserver { NotificationCenter.default.removeObserver(menuTrackingObserver) }
        releaseHotKeys()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !DocumentProfile.enabled else { return }
        recentNotes.reloadIfLibraryMoved()
    }

    func showHUD() {
        if hudPanel == nil {
            let island = HUDIslandModel()
            let hudView = ResponsiveHUDView(
                capture: capture,
                recentNotes: recentNotes,
                onOpenDocument: { [weak self] in self?.focusDocumentWindow() },
                onOpenNote: { [weak self] in self?.openHUDNote($0) },
                onOpenWeb: { [weak self] in self?.webLauncher.open() },
                onOpenList: { [weak self] in
                    self?.panels.setVisible(.timeline, true)
                    self?.focusDocumentWindow()
                },
                island: island,
                vik: loadedVik,
                vikShownElsewhere: { [panels] in panels.alyonaOnScreen },
                onSaveQuickNote: { [weak self] make in self?.saveQuickNote(make) }
            )
            hudPanel = ResponsiveHUDPanel(rootView: hudView, island: island)
        }
        hudPanel?.orderFrontRegardless()
    }

    private func openHUDNote(_ file: URL) {
        // Notes open in the main window's note list: the full Studio opens it.
        if isLight { return switchMode(to: .full, openNote: file) }
        if let entry = StudioNoteLink.resolve(file, in: recentNotes.notesByURLPath) {
            openNote(entry)
            return
        }
        // A just-saved transcript can be clicked before the library refresh lands.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.recentNotes.reload(changedFiles: [file])
            await self.recentNotes.waitUntilCurrent()
            if let entry = StudioNoteLink.resolve(file, in: self.recentNotes.notesByURLPath) {
                self.openNote(entry)
            }
        }
    }

    /// The HUD, Alyona's replies and the evening journal open a note in the main window's
    /// note list, in the note's own row, like every other place (`StudioWindowModel.open`).
    private func openNote(_ note: StudioLibraryNote) {
        panels.open(note)
        focusDocumentWindow()
    }

    func showEvening() {
        eveningPresenter.show(recentNotes: recentNotes, capture: capture,
                              onOpenNote: { [weak self] in self?.openHUDNote($0) },
                              onNoteChanged: { [weak self] in self?.noteChanged($0) },
                              onAnswerRecorded: { [weak self] in self?.catchUps.transcripts.transcriptMissing($0) })
    }

    func showFriend() {
        friendPresenter.show(capture: capture)
    }

    func showShoulders() {
        friendPresenter.show(capture: capture, mode: .shoulders(document: documentModel.fileURL))
    }

    /// The old dossier is kept beside the new one; an open conversation keeps its own until reopened.
    func rebuildShouldersDossier() {
        do {
            try ShouldersChat.setDossierAside()
            showShoulders()
        } catch {
            log("[Shoulders] dossier not set aside: \(error.localizedDescription)")
        }
    }

    var isHUDIsland: Bool { hudPanel?.island.isEnabled ?? UserDefaults.standard.bool(forKey: "WimmStudio.hudIsland") }

    func setHUDIsland(_ on: Bool) {
        showHUD()
        hudPanel?.setIslandEnabled(on)
    }

    func setHUDIslandEdge(_ edge: HUDIslandEdge) {
        hudPanel?.setIslandEdge(edge)
    }

    func toggleHUD() {
        if let panel = hudPanel, panel.isVisible {
            panel.orderOut(nil)
        } else {
            showHUD()
        }
    }

    func focusDocumentWindow() {
        if isLight { return switchMode(to: .full) }
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where !(window is ResponsiveHUDPanel)
            && !eveningPresenter.owns(window) && !friendPresenter.owns(window) {
            window.makeKeyAndOrderFront(nil)
        }
    }
}
