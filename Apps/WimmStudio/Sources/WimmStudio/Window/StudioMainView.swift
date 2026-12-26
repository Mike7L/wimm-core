import AppKit
import SwiftUI
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// Studio's main window: a toolbar and the shown panels in a row. Fixed-width
/// panels are resized at the edge that faces the flexible ones.
struct StudioMainView: View {
    @Bindable var panels: StudioWindowModel
    let documentModel: DocumentModel
    let capture: CaptureSession
    let recentNotes: RecentNotes
    let vik: VikAssistant
    var cloudSync: StudioCloudSync?
    /// A note was edited where it is open in the list (the delegate refreshes the library and sync).
    var onNoteSaved: @MainActor (URL) -> Void = { _ in }
    /// The private-mode switch was flipped here (the delegate plays the cue).
    var onPrivateModeChanged: @MainActor (Bool) -> Void = { _ in }
    var sleepPrevention: SleepPrevention

    var body: some View {
        let shown = panels.shownPanels
        HStack(spacing: 0) {
            if shown.isEmpty {
                ContentUnavailableView {
                    Label("Все панели скрыты", systemImage: "rectangle.split.3x1")
                } description: {
                    Text("Кнопки в верхней строке или ⌘1–⌘4 вернут любую.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let layout = StudioPanelLayout(shown: shown)
                ForEach(Array(shown.enumerated()), id: \.element) { index, panel in
                    if index > 0 {
                        StudioPanelSeparator(panels: panels, resizes: layout.resized(between: index - 1))
                    }
                    panelView(panel)
                        .frame(width: layout.fills(panel) ? nil : panels.width(of: panel))
                        .frame(minWidth: layout.fills(panel) ? panel.minWidth : nil,
                               maxWidth: layout.fills(panel) ? .infinity : nil)
                }
            }
        }
        .toolbar { toolbar }
        // The window closed: no editor outlives it (the open note already wrote its draft),
        // so a note asked for meanwhile is not left waiting.
        .onDisappear { panels.setEditingNote(false) }
        .onChange(of: documentModel.secretary.showsPanel) { _, shows in
            guard shows else { return }
            documentModel.secretary.showsPanel = false
            let model = documentModel
            let panels = panels
            let inbox = panels.inbox
            let recentNotes = recentNotes
            var actions = SecretaryWindowActions(
                document: { model.fileURL },
                pendingThreads: { model.threads.filter { $0.status == .open }.count },
                canStart: { !model.isEditing },
                answerComments: { model.runSecretary(.comments) },
                runPass: { model.runSecretary(.pass) })
            actions.refreshQuestions = {
                // The document panel may be hidden: the window loads the document itself.
                if model.document == nil, model.fileURL != nil { await model.load() }
                guard let document = model.document, let url = model.fileURL, model.hasSecretaryWorkspace else { return }
                inbox.update(document: document, url: url)
            }
            actions.loadedDocument = { model.document }
            actions.openSource = { id in
                guard let document = model.document, let url = model.fileURL else { return }
                Task { @MainActor in
                    let note = await StudioQuestionSource.note(id, document: document, documentURL: url,
                                                               recentNotes: recentNotes)
                    if let note { panels.open(note) } else { inbox.errorMessage = recentNotes.errorMessage ?? "Запись \(id) не найдена в библиотеке." }
                }
            }
            actions.revealBlock = { block in
                panels.setVisible(.document, true)
                panels.revealBlockID = block
            }
            actions.answerSaved = { recentNotes.reload(changedFiles: [$0]) }
            actions.showNotes = { panels.showNotes($0) }
            SecretaryWindow.show(model.secretary, inbox: inbox, actions: actions)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            panels.refreshPrivateMode()
        }
    }

    /// Questions without a paragraph are seen only in the secretary window, so its button counts them.
    private var secretaryTitle: String {
        if documentModel.secretary.isRunning { return "Секретарь работает" }
        let inbox = panels.inbox
        let unplaced = inbox.openQuestions.filter { inbox.questionBlocks[$0.number] == nil }.count
        return unplaced > 0 ? "Секретарь · \(unplaced)" : "Секретарь"
    }

    @ViewBuilder
    private func panelView(_ panel: StudioPanel) -> some View {
        switch panel {
        case .timeline:
            StudioTimelinePanelHost(recentNotes: recentNotes, document: documentModel.document, panels: panels)
        case .document:
            StudioDocumentView(model: documentModel, capture: capture, recentNotes: recentNotes,
                               cloudSync: cloudSync, panels: panels)
        case .notes:
            StudioNotesPanelHost(recentNotes: recentNotes, document: documentModel.document,
                                 panels: panels, cloudSync: cloudSync) { note, controls in
                openNote(note, controls: controls)
            }
        case .alyona:
            VikPanel(vik: vik, capture: capture, recentNotes: recentNotes, panels: panels) { [documentModel, vik, capture] in
                ModelsWindow.show(secretary: documentModel.secretary, vik: vik, capture: capture, tab: .alyona)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            ControlGroup {
                ForEach(StudioPanel.allCases) { panel in
                    Toggle(isOn: Binding(get: { panels.isVisible(panel) },
                                         set: { panels.setVisible(panel, $0) })) {
                        Label(panel.title, systemImage: panel.systemImage)
                    }
                    .help("\(panel.title) (⌘\(panel.shortcut))")
                }
            }
            .toggleStyle(.button)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if documentModel.hasSecretaryWorkspace {
                Button { documentModel.secretary.showsPanel = true } label: {
                    Label(secretaryTitle, systemImage: "wand.and.sparkles")
                        .labelStyle(.titleAndIcon)
                }
                .help("Окно секретаря: вопросы без привязки к абзацу (их число на кнопке), проход, ответы на комментарии, история")
            }
            Toggle(isOn: Binding(get: { panels.privateMode }, set: {
                panels.setPrivateMode($0)
                onPrivateModeChanged(panels.privateMode)
            })) {
                Label(panels.privateMode ? "Приватно" : "Облако",
                      systemImage: panels.privateMode ? "lock.fill" : "lock.open")
                    .labelStyle(.titleAndIcon)
            }
            .toggleStyle(.button)
            .help(panels.privateMode ? "Приватный режим: ничего не уходит в облако" : "Включить приватный режим — ничего в облако")
            Toggle(isOn: Bindable(sleepPrevention).isEnabled) {
                Label("Не засыпать",
                      systemImage: sleepPrevention.isEnabled ? "cup.and.saucer.fill" : "cup.and.saucer")
                    .labelStyle(.titleAndIcon)
            }
            .toggleStyle(.button)
            .help(sleepPrevention.isEnabled
                  ? "Mac не засыпает во время работы (нажмите, чтобы разрешить сон)"
                  : "Не давать Mac засыпать во время работы")
            StudioCaptureToolbarButton(capture: capture)
        }
    }

    /// The note opened inside the list: the whole note view, without a scroll of its own.
    private func openNote(_ note: StudioLibraryNote, controls: StudioOpenNoteControls) -> some View {
        let inTrash = note.isInTrash
        return StudioNotePanel(entry: note, panels: panels, document: documentModel.document,
                               onSave: onNoteSaved,
                               onTrash: inTrash ? nil : { file in
                                   guard await StudioNoteTrash.move(file) else { return false }
                                   // The file is gone from the library: only a full pass drops its entry.
                                   recentNotes.reload()
                                   return true
                               },
                               isInTrash: inTrash,
                               onRestore: inTrash ? { file in
                                   guard await StudioNoteTrash.restore(file) != nil else { return false }
                                   // The library pass picks the note up; the shown Trash rereads with it.
                                   recentNotes.reload()
                                   return true
                               } : nil,
                               embedded: true, listControls: controls)
            // A link to another note inside this one opens it in its own row.
            .environment(\.openURL, OpenURLAction { url in
                guard let target = StudioNoteLink.resolve(url, in: recentNotes.notesByURLPath) else {
                    return .systemAction
                }
                panels.open(target)
                return .handled
            })
    }
}

/// Which panel fills the room left over, and which panel a separator resizes.
struct StudioPanelLayout: Equatable {
    let shown: [StudioPanel]

    /// The flexible panels fill; with none shown, the last panel does.
    func fills(_ panel: StudioPanel) -> Bool {
        if panel.defaultWidth == nil { return true }
        return !shown.contains { $0.defaultWidth == nil } && panel == shown.last
    }

    private var firstFilling: Int? { shown.firstIndex(where: fills) }

    /// The separator after `shown[left]`: a fixed panel left of the filling ones
    /// grows to the right, one right of them grows to the left. Nil between two
    /// filling panels.
    func resized(between left: Int) -> StudioPanelSeparator.Resize? {
        guard let flex = firstFilling, shown.indices.contains(left + 1) else { return nil }
        if left < flex, !fills(shown[left]) { return .init(panel: shown[left], sign: 1) }
        let right = left + 1
        if right > flex, !fills(shown[right]) { return .init(panel: shown[right], sign: -1) }
        return nil
    }
}

struct StudioPanelSeparator: View {
    struct Resize: Equatable {
        let panel: StudioPanel
        /// +1: dragging right widens the panel; -1: dragging left does.
        let sign: CGFloat
    }

    let panels: StudioWindowModel
    let resizes: Resize?
    @State private var startWidth: CGFloat?
    @State private var cursorPushed = false
    @State private var hovering = false

    var body: some View {
        Divider()
            .overlay {
                if let resizes {
                    Color.clear
                        .frame(width: 9)
                        .contentShape(Rectangle())
                        .onHover { inside in
                            hovering = inside
                            updateCursor()
                        }
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = startWidth ?? panels.width(of: resizes.panel) ?? resizes.panel.minWidth
                                startWidth = start
                                panels.setWidth(start + resizes.sign * value.translation.width, for: resizes.panel)
                            }
                            .onEnded { _ in
                                startWidth = nil
                                panels.storeWidth(of: resizes.panel)
                                updateCursor()
                            })
                }
            }
            .onDisappear {
                hovering = false
                startWidth = nil
                updateCursor()
            }
    }

    /// The resize cursor stays while hovering or dragging; pushed and popped once each.
    private func updateCursor() {
        let wants = hovering || startWidth != nil
        if wants, !cursorPushed { NSCursor.resizeLeftRight.push(); cursorPushed = true }
        if !wants, cursorPushed { NSCursor.pop(); cursorPushed = false }
    }
}

/// Isolates capture state tracking so start/send/stop never invalidates `StudioMainView.body`.
private struct StudioCaptureToolbarButton: View {
    let capture: CaptureSession

    var body: some View {
        Button { capture.toggle() } label: {
            Label(capture.isRecording ? "Стоп" : "Запись",
                  systemImage: capture.isRecording ? "stop.circle.fill" : "mic.fill")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(.red)
        }
        .disabled(capture.isBusy || capture.isSending)
        .help(capture.isRecording ? "Остановить запись (⌥W)" : "Начать запись (⌥W)")
    }
}

/// Isolates `recentNotes` observation to the timeline panel.
private struct StudioTimelinePanelHost: View {
    let recentNotes: RecentNotes
    let document: PersonalDocument?
    let panels: StudioWindowModel

    var body: some View {
        StudioTimelineView(notes: recentNotes.allNotes, revision: recentNotes.revision,
                           isLoading: recentNotes.isLoading, errorMessage: recentNotes.errorMessage,
                           document: document, panels: panels)
    }
}

/// Isolates `recentNotes` and `cloudSync.cloudStates` observation to the notes panel.
private struct StudioNotesPanelHost<NoteView: View>: View {
    let recentNotes: RecentNotes
    let document: PersonalDocument?
    let panels: StudioWindowModel
    let cloudSync: StudioCloudSync?
    @ViewBuilder let noteView: (StudioLibraryNote, StudioOpenNoteControls) -> NoteView

    var body: some View {
        StudioNoteListView(notes: recentNotes.allNotes, revision: recentNotes.revision,
                           isLoading: recentNotes.isLoading, document: document,
                           panels: panels, cloudStates: cloudSync?.cloudStates,
                           errorMessage: recentNotes.errorMessage, noteView: noteView)
    }
}
