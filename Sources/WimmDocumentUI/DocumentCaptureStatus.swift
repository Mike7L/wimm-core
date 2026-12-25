import SwiftUI

public struct DocumentCaptureStatus: View {
    let capture: CaptureSession
    public init(capture: CaptureSession) { self.capture = capture }
    public var body: some View {
        if capture.phase != .idle {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text(capture.isRecording ? "Идёт запись" : "Сохранение…").font(.caption.weight(.semibold))
                    if let anchor = capture.listeningAnchor {
                        Text("“\(anchor.target.selector.quote)”").font(.caption).lineLimit(1)
                    }
                    Spacer()
                    Button("Отправить и продолжить") { Task { await capture.send() } }
                        .disabled(!capture.isRecording || capture.isSending)
                    Button("Стоп") { Task { await capture.stop() } }.disabled(!capture.isRecording || capture.isSending)
                }
                if !capture.liveText.isEmpty {
                    Text(String(capture.liveText.suffix(400))).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                Text("Щёлкните по предложению, чтобы привязать следующие слова к нему.")
                    .font(.caption2).foregroundStyle(.secondary)
            }.padding(10).background(Color.red.opacity(0.06))
        }
    }
}
