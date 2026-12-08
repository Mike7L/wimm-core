#if os(iOS)
import SwiftUI
import UIKit
import WimmDomain
import WimmInfrastructure

// Part of `SketchCaptureView`: the recording session's actions ("Ещё одна",
// finish). The view body lives in SketchCaptureView.swift. Members the two
// halves share are module-internal rather than private for that reason.

extension SketchCaptureView {
    /// "Ещё одна": save this note and record on into the next one at once.
    func performSplit() async {
        guard audioRecorder.isRecording && !audioRecorder.isPaused else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        await appState.sendRecording()
    }

    /// A note was sent (button, AirPods or silence): list it, count from now.
    func noteSent(_ segment: IOSRecordingSegment) {
        withAnimation {
            completedSegments.append(segment)
        }
        currentSegmentStart = Date()
        sendCount &+= 1
    }

    /// The toggle: stop, persist the note and leave. No review step.
    func finishRecording() async {
        guard phase == .listening else { return }
        guard audioRecorder.isRecording else {
            dismiss()
            return
        }
        withAnimation {
            phase = .processing
        }
        await appState.finishRecording()
    }

    func showAlert(message: String) {
        alertMessage = message
        showUnavailableAlert = true
    }
}
#endif
