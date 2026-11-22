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
        let segmentStart = currentSegmentStart

        if let finalizedURL = await audioRecorder.splitRecording() {
            appState.stampReplyAnchor(on: finalizedURL)
            let segment: IOSRecordingSegment
            if let meta = try? RecordingMetadata.load(for: finalizedURL) {
                segment = IOSRecordingSegment(
                    fileURL: finalizedURL, transcription: meta.transcription,
                    duration: meta.duration, timestamp: segmentStart)
                await upsertFallbackNoteCard(for: finalizedURL, transcript: meta.transcription)
            } else {
                segment = IOSRecordingSegment(
                    fileURL: finalizedURL, transcription: audioRecorder.transcribedText,
                    duration: Date().timeIntervalSince(segmentStart), timestamp: segmentStart)
            }
            withAnimation {
                completedSegments.append(segment)
            }
            currentSegmentStart = Date()
            sendCount &+= 1
            await appState.publishRecording(at: finalizedURL)
            appState.scheduleRecordingSync(for: finalizedURL)
            appState.transcribeAfterRecording(finalizedURL)
        }
    }

    /// Split segments never pass through persistNote, so without this they'd
    /// stay title-less placeholders until the desktop processes them. The card is
    /// written without refined_edited_at so desktop reprocessing can still replace it.
    func upsertFallbackNoteCard(for url: URL, transcript: String) async {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let repository = MetadataRepository()
        guard await repository.existingNoteCard(for: url) == nil else { return }
        let card = NoteCard(
            note_file: url.lastPathComponent,
            lang: nil,
            title: extractTitle(from: text),
            summary: text,
            refined_text: text,
            refined_edited_at: nil
        )
        await repository.upsertNoteCard(for: url, card: card, lang: nil)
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

    func extractTitle(from text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "Recording" }
        let sentence = normalized.split(whereSeparator: { ".!?".contains($0) }).first.map(String.init) ?? normalized
        let title = String(sentence.prefix(40)).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Recording" : title
    }

    func showAlert(message: String) {
        alertMessage = message
        showUnavailableAlert = true
    }
}
#endif
