#if os(iOS)
import Observation
import SwiftUI
import WimmDomain
import WimmInfrastructure
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

// Rows, cards and the audio player used by RecordingDetailView.

/// Collapsed source row: icon, source type, file name; expands to the full
/// original text with a share action for the underlying file.
struct SourceDisclosureRow: View {
    let source: RecordingDetailView.NoteSource
    @State private var expanded = false

    private var previewLine: String {
        source.text
            .components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: source.icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.title)
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .foregroundStyle(.primary)
                        Text(expanded ? source.fileName : previewLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    Text(source.text)
                        .font(.callout)
                        .textSelection(.enabled)

                    if let url = source.fileURL {
                        ShareLink(item: url) {
                            Label(L10n.iOS.Recording.shareFile, systemImage: "square.and.arrow.up")
                                .font(.footnote)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Rounded card section used across the detail screen.
struct DetailCard<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.footnote)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)

            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Thin iOS wrapper around the shared `NoteAudioPlayer` that configures
/// `AVAudioSession` for playback and persists the skip-silence toggle.
@MainActor
@Observable
final class AudioPlayerController {
    private static let skipSilenceDefaultsKey = "skipSilencePlayback"

    private let engine: NoteAudioPlayer
    @ObservationIgnored private var startTask: Task<Void, Never>?

    var currentTime: Double { engine.position }
    var duration: Double { engine.duration }
    var isPlaying: Bool { engine.isPlaying }
    var isReady: Bool { engine.isReady }

    var skipSilence: Bool {
        didSet {
            UserDefaults.standard.set(skipSilence, forKey: Self.skipSilenceDefaultsKey)
            engine.skipSilence = skipSilence
        }
    }

    init() {
        let savedSkipSilence = UserDefaults.standard.bool(forKey: Self.skipSilenceDefaultsKey)
        self.skipSilence = savedSkipSilence
        self.engine = NoteAudioPlayer(skipSilence: savedSkipSilence)
    }

    func load(url: URL) async {
        startTask?.cancel()
        await engine.load(url)
    }

    func play(url: URL) {
        startTask?.cancel()
        startTask = Task { [weak self] in
            do {
                guard try await RecordingAudioSession.shared.activatePlayback(), !Task.isCancelled else { return }
                self?.engine.play(url: url)
            } catch {
                log("[IOSPlayback] activation failed: \(error.localizedDescription)")
            }
        }
    }

    func pause() {
        startTask?.cancel()
        engine.pause()
    }

    func stop() {
        startTask?.cancel()
        engine.stop()
    }

    func seek(to time: Double) {
        engine.seek(to: time)
    }
}

/// The audio player card of the note screen. Only this view reads the
/// playback position, so its 10 Hz ticks re-render the card and not the
/// whole note.
struct NotePlayerCard: View {
    let player: AudioPlayerController
    let url: URL
    /// Shown until the player knows the file's own length.
    let fallbackDuration: Double

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 28) {
                Button {
                    player.seek(to: max(0, player.currentTime - 15))
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 22, weight: .medium))
                }
                .disabled(player.duration <= 0)

                Button {
                    togglePlayback()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 56))
                        .symbolRenderingMode(.hierarchical)
                }

                Button {
                    player.seek(to: min(player.duration, player.currentTime + 15))
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 22, weight: .medium))
                }
                .disabled(player.duration <= 0)

                Button {
                    player.skipSilence.toggle()
                } label: {
                    Image(systemName: player.skipSilence ? "forward.end.fill" : "forward.end")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(player.skipSilence ? WimmTheme.cinnabar : WimmTheme.rgb(0x9AA0A6))
                }
                .accessibilityLabel("Skip silence")
            }
            .buttonStyle(.plain)
            .foregroundStyle(WimmTheme.Capture.text)

            VStack(spacing: 4) {
                Slider(
                    value: Binding(
                        get: { player.currentTime },
                        set: { player.seek(to: $0) }
                    ),
                    in: 0...max(player.duration, 0.01)
                )
                .disabled(player.duration <= 0)

                HStack {
                    Text(Self.formatDuration(player.currentTime))
                    Spacer()
                    Text(Self.formatDuration(player.duration > 0 ? player.duration : fallbackDuration))
                }
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(WimmTheme.rgb(0x9AA0A6))
            }
            .tint(WimmTheme.Capture.text)
        }
        .padding(16)
        .background(WimmTheme.rgb(0x111315))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func togglePlayback() {
        if player.isPlaying {
            player.pause()
        } else {
            player.play(url: url)
        }
    }

    static func formatDuration(_ seconds: Double) -> String {
        let minutes = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", minutes, secs)
    }
}

/// The note's transcriptions side by side — Realtime, On-device, Cloud and
/// the runs a re-transcription replaced. Each opens to its text with Copy and
/// "Use as text".
struct TranscriptVariantsCard: View {
    let readings: [NoteReading]
    let bodyText: String
    let onUseAsText: (String) -> Void

    var body: some View {
        DetailCard(title: L10n.Reader.NoteView.Variants.transcriptions, systemImage: "waveform") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(readings.enumerated()), id: \.element.id) { index, reading in
                    if index > 0 { Divider().padding(.vertical, 6) }
                    TranscriptVariantRow(
                        reading: reading,
                        isBody: reading.text == bodyText.trimmingCharacters(in: .whitespacesAndNewlines),
                        onUseAsText: onUseAsText)
                }
            }
        }
    }
}

/// A reading of the note with its text, that of the split by voice put together.
struct NoteReading: Identifiable, Equatable {
    let variant: LibraryNote.Variant
    let text: String
    /// How many voices the note has.
    let speakers: Int
    var id: String { variant.id }

    static func all(of more: LibraryNote.More) -> [NoteReading] {
        more.variants.map {
            NoteReading(variant: $0, text: more.text(of: $0, speaker: L10n.Reader.NoteView.Variants.speakerLabel),
                        speakers: more.speakers?.speakers ?? 0)
        }
    }
}

private struct TranscriptVariantRow: View {
    let reading: NoteReading
    let isBody: Bool
    let onUseAsText: (String) -> Void
    @State private var isExpanded = false

    private var variant: LibraryNote.Variant { reading.variant }

    private var title: String {
        switch variant.kind {
        case .realtime: L10n.Reader.NoteView.Variants.realtime
        case .local: L10n.Reader.NoteView.Variants.local
        case .cloud: L10n.Reader.NoteView.Variants.cloud
        case .current: L10n.Reader.NoteView.Variants.current
        case .speakers: L10n.Reader.NoteView.Variants.speakers(reading.speakers)
        case .previous: L10n.Reader.NoteView.Variants.previous
        }
    }

    private var badge: String? {
        let text = [variant.provider?.uppercased(), variant.model].compactMap { $0 }.joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                Text(reading.text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 16) {
                    Button(L10n.Reader.NoteView.Variants.useAsText) { onUseAsText(reading.text) }
                        .disabled(isBody)
                    Button {
                        UIPasteboard.general.string = reading.text
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .accessibilityLabel(L10n.Common.copy)
                    Spacer(minLength: 0)
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            }
            .padding(.top, 6)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    if variant.isCurrent {
                        Text(L10n.Reader.NoteView.Variants.currentRun)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.green)
                    }
                    if isBody {
                        Text(L10n.Reader.NoteView.Variants.sameAsText)
                            .font(.caption2)
                            .italic()
                            .foregroundStyle(.tertiary)
                    }
                }
                HStack(spacing: 6) {
                    if let badge {
                        Text(badge)
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    if let date = variant.date {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                    }
                }
                .foregroundStyle(.secondary)
            }
        }
    }
}
#endif
