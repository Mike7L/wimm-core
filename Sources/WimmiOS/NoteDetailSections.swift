#if os(iOS)
import PDFKit
import SwiftUI
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

// Parts of screen 4 ("Заметка"): speaker turns, the text-version sheet,
// "Рядом по времени" and "О заметке".

/// Speaker turns with their start times; a tap starts the player there.
/// `[P003]` is the voice's card, evidence about the voice only.
///
/// Only this wrapper reads the playback clock (10 ticks a second while
/// playing); the rows below get just the playing turn's index, so they are
/// rebuilt when the highlight moves, not on every tick.
struct SpeakerTurnsList: View {
    let record: SpeakerTurnsRecord
    let player: AudioPlayerController
    let url: URL

    var body: some View {
        SpeakerTurnRows(record: record, currentIndex: currentIndex, player: player, url: url)
            .equatable()
    }

    private var currentIndex: Int? {
        guard player.isPlaying else { return nil }
        return Self.turnIndex(at: player.currentTime, in: record.turns)
    }

    /// The turn playing at `time`: the last one starting at or before it, if it
    /// has not ended yet. Turns are built in time order (`SpeakerTurns`).
    static func turnIndex(at time: Double, in turns: [SpeakerTurns.Turn]) -> Int? {
        var low = 0
        var high = turns.count
        while low < high {
            let mid = (low + high) / 2
            if turns[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        let index = low - 1
        guard index >= 0, time < turns[index].end else { return nil }
        return index
    }
}

private struct SpeakerTurnRows: View, Equatable {
    let record: SpeakerTurnsRecord
    let currentIndex: Int?
    let player: AudioPlayerController
    let url: URL

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentIndex == rhs.currentIndex && lhs.player === rhs.player
            && lhs.url == rhs.url && lhs.record == rhs.record
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(record.turns.enumerated()), id: \.offset) { index, turn in
                SpeakerTurnRow(
                    turn: turn,
                    speaker: speaker(turn.speaker),
                    isTagged: record.card(forVoice: turn.speaker) != nil,
                    isCurrent: index == currentIndex,
                    player: player,
                    url: url)
                .equatable()
            }
        }
        .padding(.horizontal, -10)
        .textSelection(.enabled)
    }

    private func speaker(_ voice: Int) -> String {
        record.card(forVoice: voice).map { "[\($0)]" } ?? L10n.iOS.Note.voice(voice)
    }
}

private struct SpeakerTurnRow: View, Equatable {
    let turn: SpeakerTurns.Turn
    let speaker: String
    let isTagged: Bool
    let isCurrent: Bool
    let player: AudioPlayerController
    let url: URL

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isCurrent == rhs.isCurrent && lhs.turn == rhs.turn && lhs.speaker == rhs.speaker
            && lhs.isTagged == rhs.isTagged && lhs.player === rhs.player && lhs.url == rhs.url
    }

    var body: some View {
        Button {
            player.seek(to: turn.start)
            if !player.isPlaying { player.play(url: url) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(speaker)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(isTagged ? WimmTheme.cobalt : WimmTheme.secondaryText)
                    Text(Duration.seconds(turn.start.rounded(.down)).formatted(.time(pattern: .minuteSecond)))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(WimmTheme.secondaryText)
                }
                .frame(width: 52, alignment: .leading)
                Text(turn.text)
                    .font(.system(size: 15))
                    .lineSpacing(3)
                    .foregroundStyle(WimmTheme.graphite)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(isCurrent ? WimmTheme.card : .clear,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(L10n.iOS.Note.playFromHere)
    }
}

/// The sheet behind "Текст: …": transcribe again (on the iPhone, or in the
/// cloud — never in private mode), and the other versions of the text.
struct NoteVersionsSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let variants: [NoteTranscriptVariant]
    let bodyText: String
    let onUseAsText: (String) -> Void
    let onFinished: () async -> Void
    let onError: (String) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    RerunButtons(queue: appState.processingQueue, url: url) { kind in
                        run(kind)
                    }
                    if !variants.isEmpty {
                        TranscriptVariantsCard(variants: variants, bodyText: bodyText, onUseAsText: onUseAsText)
                    }
                }
                .padding(16)
            }
            .background(WimmTheme.paper)
            .navigationTitle(L10n.iOS.Note.textOfNote)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.Common.done) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Same jobs as before (`transcribeLocal`, `transcribeCloud`) through the shared queue.
    private func run(_ kind: ProcessingJobKind) {
        dismiss()
        let queue = appState.processingQueue
        Task { @MainActor in
            switch await queue.run(url, kind: kind) {
            case .failed(let message): onError(message)
            default: await onFinished()
            }
        }
    }
}

private struct RerunButtons: View {
    @ObservedObject var queue: ProcessingQueue
    let url: URL
    let run: (ProcessingJobKind) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if queue.isActive(url) {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(L10n.iOS.Reprocess.running)
                        .font(.system(size: 15))
                    Spacer()
                }
                .padding(14)
            } else {
                option(L10n.iOS.Note.transcribeOnIPhone, detail: L10n.iOS.Note.transcribeOnIPhoneDetail,
                       systemImage: "iphone") { run(.transcribeLocal) }
                // Audio cannot be masked: private mode never offers the cloud.
                if !PrivateMode.isEnabled, let cloud = TranscriptKind.cloud.retranscriptionModel() {
                    Divider().padding(.leading, 50)
                    option(L10n.iOS.Note.transcribeInCloud, detail: L10n.iOS.Note.transcribeInCloudDetail(cloud),
                           systemImage: "cloud") { run(.transcribeCloud) }
                }
            }
        }
        .background(WimmTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func option(_ title: String, detail: String, systemImage: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 19))
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 15, weight: .semibold))
                    Text(detail).font(.system(size: 12)).foregroundStyle(WimmTheme.secondaryText)
                }
                Spacer()
            }
            .foregroundStyle(WimmTheme.graphite)
            .padding(.horizontal, 12)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Other notes within ±10 minutes of this one's start. Only time links them.
struct NearbyNotesSection: View {
    @EnvironmentObject var appState: AppState
    let recording: Recording

    private var nearby: [Recording] {
        NearbyNotes.nearby(appState.recordings, around: recording.timestamp,
                           excluding: { $0.id == recording.id }, date: \.timestamp)
    }

    var body: some View {
        let items = nearby
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.iOS.Note.nearby)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WimmTheme.secondaryText)
                    .textCase(.uppercase)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(items) { item in
                            NavigationLink {
                                RecordingDetailView(recording: item)
                            } label: {
                                NearbyTile(recording: item)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}

private struct NearbyTile: View {
    let recording: Recording
    @State private var facets: RecordingFacets?

    var body: some View {
        HStack(spacing: 8) {
            if let facets {
                NotePreviewSquare(recording: recording, facets: facets)
                    .scaleEffect(48 / 56)
                    .frame(width: 48, height: 48)
            } else {
                Color.clear.frame(width: 48, height: 48)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(recording.timestamp.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(WimmTheme.secondaryText)
                if let facets, let text = NoteRow.previewText(recording, facets: facets) {
                    Text(text)
                        .font(.system(size: 12))
                        .lineLimit(2)
                        .foregroundStyle(WimmTheme.graphite)
                }
            }
            .frame(maxWidth: 140, alignment: .leading)
        }
        .padding(8)
        .background(WimmTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task(id: recording.id) {
            let url = recording.fileURL
            facets = await Task.detached(priority: .utility) { RecordingFacets.read(url) }.value
        }
    }
}

/// What "О заметке" shows, read from the sidecar: plain labels, not sidecar keys.
struct NoteAbout: Equatable {
    var location: String?
    var addedAt: Date?
    var microphone: String?

    init() {}

    init(metadata: [String: Any]) {
        if let place = NoteLocation(sidecarValue: metadata[NoteLocation.metadataKey]) {
            location = String(format: "%.4f, %.4f", place.latitude, place.longitude)
        }
        addedAt = NoteAddedDate.read(metadata: metadata)
        microphone = RecordingInputDevice.displayName(metadata: metadata)
    }

    var isEmpty: Bool { location == nil && addedAt == nil && microphone == nil }
}

struct NoteAboutSection: View {
    let about: NoteAbout
    let shareSource: NoteShareSource?
    let originText: String?
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if let location = about.location {
                    row(L10n.iOS.Note.place, location, mono: true)
                }
                if let addedAt = about.addedAt {
                    row(L10n.iOS.Note.added, addedAt.formatted(date: .abbreviated, time: .shortened), mono: false)
                }
                if let microphone = about.microphone {
                    row(L10n.iOS.Note.microphone, microphone, mono: false)
                }
                if let originText {
                    row(L10n.iOS.Recording.device, originText, mono: false)
                }
                if let label = shareSource?.displayString {
                    if let url = shareSource?.url {
                        HStack(alignment: .firstTextBaseline) {
                            Text(L10n.iOS.Recording.source).foregroundStyle(WimmTheme.secondaryText)
                            Link(label, destination: url).lineLimit(1)
                        }
                    } else {
                        row(L10n.iOS.Recording.source, label, mono: false)
                    }
                }
                if let date = shareSource?.date {
                    row(L10n.iOS.Recording.sourceDate, date.formatted(date: .abbreviated, time: .shortened), mono: false)
                }
            }
            .font(.system(size: 13))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 8)
        } label: {
            Text(L10n.iOS.Note.about)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WimmTheme.graphite)
        }
        .tint(WimmTheme.graphite)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(WimmTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func row(_ label: String, _ value: String, mono: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(WimmTheme.secondaryText)
            Spacer(minLength: 12)
            Text(value)
                .font(mono ? .system(size: 12, design: .monospaced) : .system(size: 13))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
#endif
