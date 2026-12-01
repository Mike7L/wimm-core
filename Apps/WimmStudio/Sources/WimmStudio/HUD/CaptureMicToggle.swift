import SwiftUI
import WimmDocumentUI

/// Studio's states over the shared toggle: Алёна's phases come first, then capture.
extension MicToggleMode {
    struct Input: Equatable {
        var isRecording = false
        var isBusy = false
        var level: CGFloat = 0
        var isSpeech = false
        var inputTrouble = false
        var vik: VikAssistant.Phase = .idle
        var vikKeepsMicOpen = false
    }

    static func resolve(_ input: Input) -> MicToggleMode {
        let micOpen = input.vikKeepsMicOpen && input.isRecording
        switch input.vik {
        case .speaking: return .vikSpeaking(micOpen: micOpen)
        case .thinking, .finishing: return .vikThinking(micOpen: micOpen)
        case .listening where input.isRecording && !input.inputTrouble: return .vikListening
        case .listening, .idle, .failed: break
        }
        return capture(isRecording: input.isRecording, isBusy: input.isBusy, level: input.level,
                       isSpeech: input.isSpeech, inputTrouble: input.inputTrouble)
    }
}

/// `MicToggle` bound to the capture session and Алёна. It reads them in its own
/// body, so the 10 Hz level only redraws the toggle, not the whole HUD.
struct CaptureMicToggle: View {
    let capture: CaptureSession
    var vik: VikAssistant?
    var trackSize = MicToggle.barSize
    var vertical = false
    var fillsContainer = false
    var hitSize: CGSize?
    /// The collapsed pill takes its clicks in the panel, not in the view.
    var interactive = true

    var body: some View {
        let toggle = MicToggle(
            mode: MicToggleMode.resolve(.init(
                isRecording: capture.isRecording,
                isBusy: capture.isBusy,
                level: CGFloat(capture.level),
                isSpeech: capture.isSpeech && !capture.isWaitingForOwner,
                inputTrouble: capture.inputTrouble,
                vik: vik?.phase ?? .idle,
                vikKeepsMicOpen: vik?.keepMicOpen ?? false)),
            level: CGFloat(capture.level),
            countdown: capture.pendingSend.flatMap {
                MicToggleCountdown.make(quietSeconds: $0.quietSeconds, totalSeconds: $0.totalSeconds)
            },
            sendCount: capture.sendCount,
            failed: vik?.phase == .failed,
            trackSize: trackSize,
            vertical: vertical,
            fillsContainer: fillsContainer)
        if interactive {
            Button { capture.toggle() } label: {
                toggle
                    .frame(minWidth: hitSize?.width, minHeight: hitSize?.height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .keyboardShortcut("x", modifiers: [])
            .help(capture.isRecording ? "Stop recording (⌥W; X in HUD)" : "Start recording (⌥W; X in HUD)")
            .accessibilityLabel(capture.isRecording ? "Recording" : "Record")
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(capture.isRecording ? "On" : "Off")
        } else {
            toggle.accessibilityHidden(true)
        }
    }
}
