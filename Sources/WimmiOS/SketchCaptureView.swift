#if os(iOS)
import SwiftUI
import UIKit
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

// MARK: - Capture Phase Enum
enum CapturePhase {
    case listening
    case processing
}

/// Screen 2, the recording. On top: collapse, the AirPods/iPhone switch, pulse.
/// In the middle one feed by time: live text segments and the photos and scans
/// added meanwhile. Below: "+", the toggle (indicator and stop at once) and
/// "Ещё одна" (save and start the next note). No timer, no pause.
struct SketchCaptureView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var audioRecorder: ReliableRecorder
    @Environment(\.dismiss) var dismiss

    @State var phase: CapturePhase = .listening
    @State var completedSegments: [IOSRecordingSegment] = []
    /// Photos and scans added on this screen, each its own note.
    @State var addedMedia: [CaptureFeedMedia] = []
    @State var sessionStart = Date()
    @State var currentSegmentStart = Date()
    /// Bumped by "Ещё одна": the toggle flashes "note sent".
    @State var sendCount: UInt64 = 0
    @State var shownGroup: CaptureFeedGroup?
    /// The AirPods/iPhone switch: shown or not, the lit position, the headset's name.
    @StateObject private var micSwitch = MicrophoneSwitchModel()
    @State var showUnavailableAlert = false
    @State var alertMessage = ""

    private typealias C = WimmTheme.Capture

    var body: some View {
        VStack(spacing: 0) {
            headerRow
                .padding(.horizontal, 16)
                .padding(.top, 10)

            if let anchor = appState.replyAnchor {
                Text(anchor.question.map(L10n.iOS.Reply.toQuestion) ?? L10n.iOS.Reply.to(anchor.heading ?? ""))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(C.pastText)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }

            feed
                .padding(.top, 14)

            controls
                .padding(.horizontal, 8)
                .padding(.top, 18)
                .padding(.bottom, 12)
        }
        .background(C.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .alert(L10n.iOS.Error.unavailable, isPresented: $showUnavailableAlert) {
            Button(L10n.Common.ok, role: .cancel) { }
        } message: {
            Text(alertMessage)
        }
        .sheet(item: $shownGroup) { group in
            CaptureMediaGroupSheet(group: group)
        }
        .onChange(of: appState.splitRequest) { _, _ in
            // AirPods press: the note is sent and recording goes on, as "Ещё одна".
            Task { await performSplit() }
        }
        .onChange(of: appState.lastSentNote?.id) { _, _ in
            if let segment = appState.lastSentNote { noteSent(segment) }
        }
        .onChange(of: audioRecorder.failureCount) { _, _ in
            showAlert(message: L10n.HUD.Error.recordingFailed)
        }
        .onChange(of: audioRecorder.isRecording) { _, isRecording in
            guard isRecording else { return }
            currentSegmentStart = Date()
            sessionStart = Self.feedClockStart(
                screenOpened: sessionStart, noteStarted: currentSegmentStart,
                isFirstNote: completedSegments.isEmpty)
        }
        .onAppear {
            sessionStart = Date()
            currentSegmentStart = sessionStart
            if !audioRecorder.isRecording {
                Task { await audioRecorder.startRecording() }
            }
        }
    }

    // MARK: - Header

    var headerRow: some View {
        HStack {
            Button {
                // The recording goes on; the record button brings the screen back.
                appState.showCapture = false
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(C.control)
                    .frame(width: 44, height: 44)
                    .background(C.surface, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.iOS.Capture.collapse)
            .disabled(phase == .processing)

            Spacer()
            microphoneSwitch
            Spacer()

            Group {
                if let bpm = audioRecorder.heartRateBPM {
                    VStack(spacing: 1) {
                        Image(systemName: "heart")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(C.currentTime)
                        Text("\(bpm)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(C.pastText)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.iOS.Capture.heartRate(bpm))
                } else {
                    Color.clear
                }
            }
            .frame(width: 44, height: 44)
        }
    }

    /// AirPods / iPhone, two positions; absent without a headset (decision 16).
    /// The lit position is the microphone that records now, not the setting,
    /// and the headset side carries the headset's own name (`MicrophoneSwitch`).
    private var microphoneSwitch: some View {
        let state = micSwitch.state
        let headset = state.headsetTitle ?? L10n.iOS.Capture.microphoneHeadset
        let iPhone = L10n.iOS.Capture.microphoneIPhoneShort
        // The container is there without the switch too, so the model keeps
        // hearing about the recording.
        return ZStack {
            if state.isOffered {
                HStack(spacing: 2) {
                    micOption(.bluetoothWhenConnected, title: headset,
                              systemImage: MicrophoneSwitch.headsetSymbol(for: state.headsetName),
                              selected: state.selected == .bluetoothWhenConnected)
                    micOption(.builtInOnly, title: iPhone, systemImage: "iphone",
                              selected: state.selected == .builtInOnly)
                        .fixedSize()
                }
                .padding(3)
                .background(C.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(C.border, lineWidth: 1))
                .contextMenu {
                    if audioRecorder.voiceProcessingActive {
                        Button {
                            RecordingAudioSession.showMicrophoneModes()
                        } label: {
                            Label(L10n.iOS.Capture.microphoneModes, systemImage: "waveform.badge.mic")
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L10n.iOS.Capture.switchMicrophone)
                .accessibilityValue(L10n.iOS.Capture.input(state.selected == .builtInOnly ? iPhone : headset))
            }
        }
        .onChange(of: audioRecorder.isRecording, initial: true) { _, isRecording in
            micSwitch.recordingChanged(isRecording)
        }
        .onChange(of: audioRecorder.inputName) { _, _ in micSwitch.refresh() }
        .onChange(of: audioRecorder.canSwitchMicrophone) { _, _ in micSwitch.refresh() }
    }

    private func micOption(_ position: RecordingMicrophonePreference, title: String,
                           systemImage: String, selected: Bool) -> some View {
        Button {
            guard !selected, audioRecorder.isRecording else { return }
            // The tapped position is lit at once; the recorder moves the audio
            // session off the main thread and the route change brings the rest.
            micSwitch.tapped(position)
            audioRecorder.switchMicrophone(to: position)
        } label: {
            HStack(spacing: 5) {
                // Cinnabar marks the microphone the recording comes from.
                Image(systemName: systemImage)
                    .foregroundStyle(selected ? WimmTheme.cinnabar : WimmTheme.rgb(0x9AA0A6))
                Text(title)
                    .lineLimit(1)
                    .foregroundStyle(selected ? WimmTheme.rgb(0x111315) : WimmTheme.rgb(0x9AA0A6))
            }
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(selected ? C.text : .clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Feed

    private var feed: some View {
        let entries = CaptureFeed.entries(
            segments: completedSegments.map { .init(id: $0.id, time: $0.timestamp, text: $0.transcription) },
            media: addedMedia)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Spacer(minLength: 0)
                    ForEach(entries) { entry in
                        switch entry {
                        case .text(let segment):
                            feedText(time: segment.time, text: segment.text, isCurrent: false)
                        case .media(let group):
                            feedMedia(group)
                        }
                    }
                    feedText(time: currentSegmentStart, text: audioRecorder.transcribedText, isCurrent: true)
                        .id("current")
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: audioRecorder.transcribedText) { _, _ in
                proxy.scrollTo("current", anchor: .bottom)
            }
            .onChange(of: entries.count) { _, _ in
                withAnimation { proxy.scrollTo("current", anchor: .bottom) }
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// The feed's times count from the start of the first note, not from the
    /// moment the screen opened: a start that took 4 s (AirPods refusing the
    /// recorder, 2.12) left the first row at a standing "00:04", which read
    /// as a clock that had stopped. They are start times, not a timer.
    nonisolated static func feedClockStart(screenOpened: Date, noteStarted: Date, isFirstNote: Bool) -> Date {
        isFirstNote ? noteStarted : screenOpened
    }

    private func offset(_ time: Date) -> String {
        let seconds = max(0, Int(time.timeIntervalSince(sessionStart).rounded()))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func feedText(time: Date, text: String, isCurrent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(offset(time))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(isCurrent ? C.currentTime : C.time)
            if !text.isEmpty {
                Text(text)
                    .font(.system(size: 16))
                    .lineSpacing(4)
                    .foregroundStyle(isCurrent ? Color.white : C.pastText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func feedMedia(_ group: CaptureFeedGroup) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(offset(group.time))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(C.time)
            Button {
                shownGroup = group
            } label: {
                HStack(spacing: 6) {
                    ForEach(group.shown) { item in
                        CaptureMediaThumb(media: item, size: CGSize(width: 82, height: 62))
                    }
                    if group.hiddenCount > 0 {
                        Text("+\(group.hiddenCount)")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(C.control)
                            .frame(width: 82, height: 62)
                            .background(C.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(C.border, lineWidth: 1))
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.iOS.Capture.addedInRow(group.items.count))
        }
    }

    // MARK: - Controls

    private var controls: some View {
        HStack(alignment: .top) {
            VStack(spacing: 8) {
                AddToWimmMenu(onAdded: added) {
                    Image(systemName: "plus")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(C.control)
                        .frame(width: 60, height: 60)
                        .background(C.surface, in: Circle())
                        .overlay(Circle().strokeBorder(C.border, lineWidth: 1))
                }
                Text(L10n.iOS.Capture.add)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(C.pastText)
            }
            .frame(width: 92)
            .disabled(phase == .processing)

            Spacer(minLength: 0)

            VStack(spacing: 8) {
                Button {
                    Task { await finishRecording() }
                } label: {
                    MicToggle(
                        mode: toggleMode,
                        level: CGFloat(audioRecorder.level),
                        sendCount: sendCount,
                        trackSize: CGSize(width: 176, height: 60))
                    .shadow(color: WimmTheme.cinnabar.opacity(toggleMode == .speech ? 0.35 : 0), radius: 10)
                }
                .buttonStyle(.plain)
                .disabled(phase == .processing)
                .accessibilityLabel(L10n.iOS.Capture.stopAndSave)
                .accessibilityValue(toggleAccessibilityValue)

                if audioRecorder.inputSilent {
                    Text(silentInputMessage)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(C.pastText)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(width: 176)

            Spacer(minLength: 0)

            VStack(spacing: 8) {
                Button {
                    Task { await performSplit() }
                } label: {
                    Image(systemName: "arrow.right.to.line")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(C.control)
                        .frame(width: 60, height: 60)
                        .background(C.surface, in: Circle())
                        .overlay(Circle().strokeBorder(C.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.iOS.Capture.nextNoteHint)
                Text(L10n.iOS.Capture.nextNote)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(C.pastText)
            }
            .frame(width: 92)
            .disabled(phase == .processing || !audioRecorder.isRecording)
        }
    }

    private var toggleMode: MicToggleMode {
        MicToggleMode.capture(
            isRecording: audioRecorder.isRecording,
            isBusy: phase == .processing,
            level: CGFloat(audioRecorder.level),
            isSpeech: audioRecorder.isSpeech,
            inputTrouble: audioRecorder.inputSilent)
    }

    private var toggleAccessibilityValue: String {
        switch toggleMode {
        case .speech: L10n.iOS.Capture.stateSpeech
        case .sound: L10n.iOS.Capture.stateSound
        case .trouble: silentInputMessage
        default: L10n.iOS.Capture.stateQuiet
        }
    }

    private var silentInputMessage: String {
        let name = audioRecorder.inputName ?? ""
        return name.localizedCaseInsensitiveContains("airpods")
            ? L10n.iOS.Capture.airPodsSilent : L10n.iOS.Capture.microphoneSilent
    }

    private func added(_ urls: [URL]) {
        let now = Date()
        withAnimation {
            addedMedia.append(contentsOf: urls.map { CaptureFeedMedia(url: $0, addedAt: now) })
        }
    }
}
#endif
