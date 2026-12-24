#if os(iOS)
import SwiftUI
import WimmDomain
import WimmInfrastructure
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

struct RecordingDetailView: View {
    let recording: Recording
    @EnvironmentObject private var appState: AppState
    @State private var player = AudioPlayerController()
    /// The text shown and edited; nil until it is read, and then there is no editing.
    @State private var noteBody: NoteBody?
    @State private var detailImage: UIImage?
    @State private var showPhotoViewer = false
    @State private var card: NoteCard?
    @State private var originText: String?
    @State private var shareSource: NoteShareSource?
    @State private var isEditing = false
    @State private var bodyDraft = ""
    @State private var saveError: String?
    @State private var autosave: Task<Void, Never>?
    /// The body was written since the last sync: leaving the editor or the
    /// screen, or the app going to the background, hands it to iCloud once.
    @State private var hasUnsyncedEdit = false
    @State private var showsSaved = false
    /// The last text that an edit, here or on another device, replaced.
    @State private var earlierText: String?
    /// The note was read again while its editor was open.
    @State private var needsReload = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var reprocessError: String?
    @State private var transcriptVariants: [NoteTranscriptVariant] = []
    @State private var turns: SpeakerTurnsRecord?
    @State private var about = NoteAbout()
    @State private var showVersions = false
    @State private var currentRun: TranscriptRun?
    /// Screen 5: the scan's recognized text (OCR in the sidecar) and which view shows.
    @State private var scanText: String?
    @State private var showsScanText = false
    @FocusState private var editorFocused: Bool

    private var kind: NoteContent.Kind {
        recording.mediaKind
    }

    /// Checked once per load (`reloadNote`); until then a direct check.
    @State private var knownFileExists: Bool?

    private var fileExists: Bool {
        knownFileExists ?? FileManager.default.fileExists(atPath: recording.fileURL.path)
    }

    /// The note body shown front and center (`NoteBody`). The first manual
    /// edit promotes it into refined_text.
    private var bodyText: String { noteBody?.text ?? "" }

    private var isUserEdited: Bool {
        card?.refined_edited_at != nil
    }

    /// The photo importer stores a localized "Photo" placeholder as the
    /// transcription; repeating it under the image is noise. Real OCR text
    /// would differ from the title and still shows up.
    private func isPlaceholder(_ text: String) -> Bool {
        guard kind == .image else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == card?.title || trimmed == L10n.iOS.Capture.photo
    }

    /// Pasted text is saved as transcription, summary and refined_text at
    /// once, a long file's start as its summary — showing the same text twice
    /// helps nobody.
    private var summaryText: String? {
        guard let summary = card?.summary, !summary.isEmpty else { return nil }
        if summary == bodyText { return nil }
        return bodyText.hasPrefix(summary.trimmingCharacters(in: .whitespacesAndNewlines)) ? nil : summary
    }

    private var navigationTitle: String {
        switch kind {
        case .audio: return L10n.iOS.Recording.title
        case .image: return L10n.iOS.Recording.titlePhoto
        case .text: return L10n.iOS.Recording.titleNote
        case .pdf, .document: return L10n.iOS.Recording.titleDocument
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header

                switch kind {
                case .pdf:
                    if let scanText, !scanText.isEmpty {
                        Picker(L10n.iOS.Note.scanView, selection: $showsScanText) {
                            Text(L10n.iOS.Note.page).tag(false)
                            Text(L10n.iOS.Note.text).tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    if showsScanText, let scanText {
                        Text(scanText)
                            .font(.system(size: 15))
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .background(WimmTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    } else {
                        PDFViewer(url: recording.fileURL)
                            .frame(height: 500)
                            .background(WimmTheme.card)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                case .image:
                    photoCard
                case .audio:
                    if fileExists {
                        NotePlayerCard(player: player, url: recording.fileURL,
                                       fallbackDuration: recording.durationSeconds)
                    }
                case .text:
                    EmptyView()
                case .document:
                    documentCard
                }

                if kind == .audio, !isEditing, let versionLine {
                    Button {
                        showVersions = true
                    } label: {
                        HStack(spacing: 8) {
                            Text(versionLine)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WimmTheme.graphite)
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(WimmTheme.card, in: Capsule())
                        .overlay(Capsule().strokeBorder(WimmTheme.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(L10n.iOS.Note.versionsHint)
                }

                if !isEditing, let turns, showsTurns {
                    SpeakerTurnsList(record: turns, player: player, url: recording.fileURL)
                } else if isEditing || (!bodyText.isEmpty && !isPlaceholder(bodyText) && !bodyIsScanText) {
                    noteBodyCard
                }

                if !sources.isEmpty {
                    sourcesSection
                }

                if card != nil {
                    if let summaryText {
                        DetailCard(title: L10n.iOS.Recording.summary, systemImage: "text.alignleft") {
                            Text(summaryText)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                    }

                }

                NearbyNotesSection(recording: recording)

                NoteAboutSection(about: about, shareSource: shareSource, originText: originText)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .background(WimmTheme.paper)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !isEditing {
                    Button {
                        startEditing()
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .accessibilityLabel(L10n.iOS.Recording.edit)
                    .disabled(noteBody?.isEditable != true)
                }
                ShareLink(item: recording.fileURL)
            }
        }
        .sheet(isPresented: $showVersions) {
            NoteVersionsSheet(
                url: recording.fileURL,
                variants: visibleVariants,
                bodyText: bodyText,
                onUseAsText: { text in
                    showVersions = false
                    useAsText(text)
                },
                onFinished: { await reloadNote() },
                onError: { reprocessError = $0 })
            .environmentObject(appState)
        }
        .fullScreenCover(isPresented: $showPhotoViewer) {
            PhotoViewerScreen(url: recording.fileURL)
        }
        .alert(L10n.iOS.NewNote.saveFailed, isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button(L10n.Common.ok) { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
        .alert(L10n.iOS.Reprocess.failedTitle, isPresented: Binding(
            get: { reprocessError != nil },
            set: { if !$0 { reprocessError = nil } }
        )) {
            Button(L10n.Common.ok) { reprocessError = nil }
        } message: {
            Text(reprocessError ?? "")
        }
        .task {
            await reloadNote()
            if kind == .audio, fileExists {
                await player.load(url: recording.fileURL)
            } else if kind == .image {
                let url = recording.fileURL
                detailImage = await Task.detached(priority: .userInitiated) {
                    ImageDownsampler.image(at: url, maxPixel: 1400)
                }.value
            }
        }
        .onDisappear {
            player.stop()
            // Leaving mid-edit keeps what was typed.
            flushEdit()
            // This screen is gone, and its own alert with it.
            if isEditing, let saveError {
                appState.refusedEdit = RefusedEdit(text: bodyDraft, reason: saveError)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS may end a backgrounded app without another callback.
            if phase != .active { flushEdit() }
        }
    }

    /// Shared in from another app: where it came from and when the original
    /// was made. The rows above keep showing the import time.
    @ViewBuilder
    private func shareSourceRows(_ source: NoteShareSource) -> some View {
        if let label = source.displayString {
            Divider()
            LabeledContent(L10n.iOS.Recording.source) {
                if let url = source.url {
                    Link(label, destination: url)
                        .lineLimit(1)
                } else {
                    Text(label)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        if let date = source.date {
            Divider()
            LabeledContent(L10n.iOS.Recording.sourceDate) {
                Text(date.formatted(date: .abbreviated, time: .shortened))
            }
        }
    }

    // MARK: - Re-run with external models

    private func reloadNote() async {
        let url = recording.fileURL
        // One sidecar parse gives the card and the fields below.
        let (metadata, sidecarCard) = await MetadataRepository().metadataAndNoteCard(for: url)
        let loaded = await Task.detached(priority: .userInitiated) { NoteBody.load(url) }.value
        // An open editor goes on from the text it showed.
        if !isEditing {
            card = sidecarCard ?? recording.note
            noteBody = loaded
        } else {
            needsReload = true
        }
        earlierText = await Self.history.versions(for: url)
            .last { $0.text != loaded.text && $0.text != loaded.source }?.text
        knownFileExists = FileManager.default.fileExists(atPath: url.path)
        originText = NoteOrigin.displayString(
            metadata: metadata,
            fileName: recording.fileURL.lastPathComponent
        )
        shareSource = NoteShareSource(metadata: metadata)
        transcriptVariants = NoteTranscriptVariant.variants(fromSidecar: metadata)
            .map { $0.rendered(speakerLabel: L10n.Reader.NoteView.Variants.speakerLabel) }
        let transcriptionValue = TranscriptRuns.transcription(fromSidecar: metadata)
        turns = (transcriptionValue?[SpeakerTurnsRecord.sidecarKey])
            .flatMap { SpeakerTurnsRecord(sidecarValue: $0) }
            .flatMap { $0.isMultiSpeaker ? $0 : nil }
        about = NoteAbout(metadata: metadata)
        if kind == .pdf {
            let ocr = (metadata["ocr"] as? [String: Any])?["text"] as? String
            let extracted = (metadata["document"] as? [String: Any])?["text"] as? String
            scanText = [ocr, extracted].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        currentRun = transcriptionValue.flatMap { value in
            TranscriptRuns.runs(in: value).first(where: \.isCurrent)
        }
    }

    /// A single transcript identical to the body tells the reader nothing.
    private var visibleVariants: [NoteTranscriptVariant] {
        let body = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if transcriptVariants.count == 1, transcriptVariants[0].text == body { return [] }
        return transcriptVariants
    }

    /// "Use as text" on a transcription: an ordinary body edit, so it is
    /// marked edited and syncs like one.
    private func useAsText(_ text: String) {
        writeBody(text)
        isEditing = false
        publishEdit()
    }

    // MARK: - Note Body (editable refined text)

    private var noteBodyCard: some View {
        DetailCard(title: L10n.iOS.Recording.note, systemImage: "text.alignleft") {
            VStack(alignment: .leading, spacing: 10) {
                if isEditing {
                    TextEditor(text: $bodyDraft)
                        .focused($editorFocused)
                        .font(.body)
                        .frame(minHeight: 180)
                        .scrollContentBackground(.hidden)
                        .onChange(of: bodyDraft) { _, _ in scheduleAutosave() }

                    HStack {
                        if showsSaved {
                            Text(L10n.Reader.NoteView.saved)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.Common.done) {
                            finishEditing()
                        }
                        .fontWeight(.semibold)
                    }
                    .font(.subheadline)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array((noteBody?.pieces ?? []).enumerated()), id: \.offset) { _, piece in
                            Text(piece)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                    }

                    if isUserEdited {
                        Label(L10n.iOS.Recording.edited, systemImage: "pencil")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func startEditing() {
        let current = bodyText
        bodyDraft = isPlaceholder(current) ? "" : current
        showsSaved = false
        isEditing = true
        editorFocused = true
    }

    /// A pause in typing this long writes the draft.
    private static let autosaveDelay: Duration = .milliseconds(800)

    private func scheduleAutosave() {
        guard isEditing else { return }
        autosave?.cancel()
        autosave = Task {
            try? await Task.sleep(for: Self.autosaveDelay)
            guard !Task.isCancelled, isEditing else { return }
            if writeBody(bodyDraft) { showsSaved = true }
        }
    }

    /// «Done»: write what is left, leave the editor, then sync once.
    private func finishEditing() {
        writeRest()
        // A refused text stays in the editor, to be copied.
        guard saveError == nil else { return }
        isEditing = false
        publishEdit()
        if needsReload {
            needsReload = false
            Task { await reloadNote() }
        }
    }

    private func flushEdit() {
        if isEditing { writeRest() }
        publishEdit()
    }

    private func writeRest() {
        autosave?.cancel()
        writeBody(bodyDraft)
        // Sync may have put another text over one that was already saved.
        if hasUnsyncedEdit, saveError == nil, let noteBody, NoteBody.load(noteBody.file).text != noteBody.text {
            saveError = L10n.iOS.Recording.changedElsewhere
        }
    }

    private static let history = NoteVersionStore()

    /// Writes the body locally; a cleared editor never replaces the text.
    /// Returns whether anything was written.
    @discardableResult
    private func writeBody(_ text: String) -> Bool {
        // Nothing changed — don't promote an untouched transcription into
        // refined_text and don't lock it against reprocessing.
        guard let noteBody, text != bodyText || noteBody.isFileBehind,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }

        let title = Self.extractTitle(from: text)
        // Before saving, so that a refused text is among the sources ("Earlier text").
        Task { [previous = bodyText] in
            await Self.history.record(previous: previous, new: text, source: .manual, for: noteBody.file)
        }
        do {
            self.noteBody = try noteBody.saving(text, title: title, with: RustCore.shared)
        } catch {
            saveError = error as? NoteEdit.Failure == .changedElsewhere ? L10n.iOS.Recording.changedElsewhere : error.localizedDescription
            return false
        }

        var newCard = card ?? NoteCard(
            note_file: noteBody.file.lastPathComponent, lang: nil, title: title, summary: text)
        newCard.refined_text = text
        newCard.refined_edited_at = Date()
        if kind == .text {
            newCard.title = title
            newCard.summary = text
        }
        card = newCard
        hasUnsyncedEdit = true
        return true
    }

    /// Autosave writes on every pause; iCloud and the note list get the edit
    /// once, when editing ends.
    private func publishEdit() {
        guard hasUnsyncedEdit else { return }
        hasUnsyncedEdit = false
        // The view can disappear before the upload finishes. Refresh just
        // this row locally without waiting for CloudKit.
        Task { [appState, url = recording.fileURL] in
            await appState.recordingList.publish(at: url)
            await appState.enqueueSync(for: url)
            // The upload may have merged another device's later text.
            await reloadNote()
        }
    }

    private static func extractTitle(from text: String) -> String {
        let firstLine = text
            .components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return String(firstLine.trimmingCharacters(in: .whitespaces).prefix(60))
    }

    // MARK: - Sources (collapsed originals)

    struct NoteSource: Identifiable {
        let id: String
        let icon: String
        let title: String
        let fileName: String
        let fileURL: URL?
        let text: String
    }

    /// The raw material a note was built from: transcription, extracted
    /// document text. Shown collapsed below the body,
    /// and only when it actually differs from what the body already shows.
    private var sources: [NoteSource] {
        var result: [NoteSource] = []

        let raw = (noteBody?.source ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRefined = !(card?.refined_text ?? "").isEmpty
        let shownAsVariant = kind == .audio && !visibleVariants.isEmpty
        if !raw.isEmpty, hasRefined, !isPlaceholder(raw), !shownAsVariant,
           raw != bodyText.trimmingCharacters(in: .whitespacesAndNewlines) {
            let (icon, title): (String, String)
            switch kind {
            case .audio:
                (icon, title) = ("waveform", L10n.iOS.Chat.transcription)
            case .image:
                (icon, title) = ("text.viewfinder", L10n.iOS.Recording.sourceOCR)
            case .text:
                (icon, title) = ("doc.text", L10n.iOS.Recording.text)
            case .pdf, .document:
                (icon, title) = ("doc.text", L10n.iOS.Recording.sourceDocument)
            }
            result.append(NoteSource(
                id: "primary",
                icon: icon,
                title: title,
                fileName: recording.fileURL.lastPathComponent,
                fileURL: fileExists ? recording.fileURL : nil,
                text: raw
            ))
        }
        if let earlierText {
            result.append(NoteSource(id: "earlier", icon: "clock.arrow.circlepath",
                                     title: L10n.iOS.Recording.earlierText, fileName: "", fileURL: nil, text: earlierText))
        }
        return result
    }

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L10n.iOS.Recording.sources, systemImage: "tray.full")
                .font(.footnote)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)

            ForEach(sources) { source in
                SourceDisclosureRow(source: source)
            }
        }
    }

    private var audioDuration: Double {
        player.duration > 0 ? player.duration : recording.durationSeconds
    }

    /// The photo itself is the note content: edge-to-edge card, tap to zoom.
    private var photoCard: some View {
        Group {
            if let detailImage {
                Button {
                    showPhotoViewer = true
                } label: {
                    Image(uiImage: detailImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
                    .frame(height: 260)
                    .overlay {
                        if fileExists {
                            ProgressView()
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 32))
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
    }

    private var documentCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "doc.fill")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(recording.fileURL.lastPathComponent)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(2)
                Text(recording.fileURL.pathExtension.uppercased())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var currentRecording: Recording {
        appState.recordings.first { $0.id == recording.id } ?? recording
    }

    /// Decision: the label is the start of the text, no title; above it the
    /// date, time and kind.
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(headerLine)
                .font(.system(size: 13))
                .foregroundStyle(WimmTheme.secondaryText)
            if let lead {
                Text(lead)
                    .font(.system(size: 20, weight: .semibold))
                    .lineSpacing(2)
                    .lineLimit(4)
                    .foregroundStyle(WimmTheme.graphite)
            }
        }
    }

    private var headerLine: String {
        var parts = [recording.timestamp.formatted(.dateTime.weekday(.wide).day().month(.wide)),
                     recording.timestamp.formatted(date: .omitted, time: .shortened)]
        if kind == .audio, audioDuration > 0 {
            parts.append(L10n.iOS.Note.voiceDuration(formatDuration(audioDuration)))
        }
        return parts.joined(separator: " · ")
    }

    /// The first words of the note; nothing for a photo or scan without text.
    private var lead: String? {
        // Not the whole text: this runs at every keystroke of the editor.
        let text = bodyText.prefix(400).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isPlaceholder(text) else { return nil }
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > 160 ? String(line.prefix(160)) + "…" : line
    }

    /// "Текст: Parakeet · 14:09": which run the text is; the sheet has the rest.
    private var versionLine: String? {
        guard let currentRun else {
            return transcriptVariants.isEmpty ? nil : L10n.iOS.Note.versionLive
        }
        let name = currentRun.kind.map { kind -> String in
            switch kind {
            case .local: "Parakeet"
            case .cloud: currentRun.model ?? "Gemini"
            case .realtime: L10n.iOS.Note.heardWhileRecording
            }
        } ?? (currentRun.model ?? currentRun.provider ?? "—")
        let time = currentRun.startedAt.map { " · " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
        return L10n.iOS.Note.versionLine(name + time)
    }

    /// A scan's body is its recognized text, already behind "Текст".
    private var bodyIsScanText: Bool {
        guard kind == .pdf, let scanText, !isUserEdited else { return false }
        return bodyText.trimmingCharacters(in: .whitespacesAndNewlines) == scanText
    }

    /// Turns replace the plain body unless the text was edited by hand.
    private var showsTurns: Bool { !isUserEdited }

    private func formatDuration(_ seconds: Double) -> String {
        NotePlayerCard.formatDuration(seconds)
    }
}
#endif
