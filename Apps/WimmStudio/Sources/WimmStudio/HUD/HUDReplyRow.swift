import AppKit
import SwiftUI
import WimmDomain

enum HUDReplyPlacement: Equatable {
    case hidden, afterNote(UUID), afterNotes, afterLive

    init(listening: Bool, source: URL?, recording: URL?, savedID: UUID?) {
        if listening || (source != nil && source == recording) { self = .afterLive }
        else if let savedID { self = .afterNote(savedID) }
        else { self = .afterNotes }
    }
}

/// Read the observable reply in the row's own body. An inline ForEach
/// previously left the status on screen after speech finished.
struct HUDReplyRow: View {
    let vik: VikAssistant
    let source: Note?
    let recentNotes: RecentNotes
    @Binding var expandedRequest: String?
    let onOpenNote: (URL) -> Void
    let onOpenDocument: () -> Void
    let copyText: (String) -> Void

    var body: some View {
        let finished = vik.phase == .idle && !vik.answer.isEmpty
        let collapsed = finished && expandedRequest != vik.request && source != nil
            && recentNotes.notes.last?.id != source?.id
        let title = source.map { "Алёна · \($0.absoluteDate.formatted(.dateTime.hour().minute()))" } ?? "Алёна"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 9, weight: .bold))
                    .accessibilityHidden(true)
                Text(finished && vik.answerWait == nil ? title : vik.status)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .lineLimit(2)
                    .truncationMode(vik.phase == .listening ? .head : .tail)
                Spacer(minLength: 0)
                if vik.phase == .listening, !vik.request.isEmpty {
                    Button { vik.sendNow() } label: { Image(systemName: "paperplane.fill") }
                        .help("Отправить запрос Алёне")
                }
                if vik.isResponding || vik.phase == .listening {
                    Button { vik.cancel() } label: { Image(systemName: "stop.circle") }
                        .help("Остановить Алёну")
                } else {
                    if finished {
                        Button { copyText(vik.answer) } label: { Image(systemName: "doc.on.doc") }
                            .help("Скопировать ответ")
                    }
                    if let url = vik.savedReply {
                        Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "arrow.up.forward.square") }
                            .help("Открыть сохранённый ответ")
                    }
                    Button { vik.dismiss() } label: { Image(systemName: "xmark") }
                        .help("Убрать ответ из ленты")
                }
            }
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            if source == nil, vik.phase != .listening, !vik.request.isEmpty {
                Text("Ты: \(vik.request)").foregroundStyle(.secondary)
            }
            if !vik.answer.isEmpty {
                Text(VikReplyText.attributed(vik.answer, noteLabel: vikNoteLabel))
                    .lineLimit(collapsed ? 2 : nil)
                    .textSelection(.enabled)
                    .environment(\.openURL, OpenURLAction { url in
                        openVikReference(url)
                        return .handled
                    })
            }
            if collapsed {
                Button("Показать целиком") { expandedRequest = vik.request }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            if let error = vik.errorMessage {
                Text(error).foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12, weight: .medium, design: .rounded))
        .buttonStyle(.plain)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
        .padding(.leading, source == nil ? 0 : 16)
    }

    private func vikNote(id: String) -> Note? {
        recentNotes.notes.first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }
    }

    private func vikNoteLabel(_ id: String) -> String? {
        vikNote(id: id).map { "заметка \($0.absoluteDate.formatted(.dateTime.hour().minute()))" }
    }

    private func openVikReference(_ url: URL) {
        guard url.scheme == VikReplyText.scheme else { return }
        if url.host == "note" {
            if let note = vikNote(id: url.lastPathComponent) { onOpenNote(note.fileURL) }
        } else {
            onOpenDocument()
        }
    }
}

/// Vik's citations as short links instead of raw `[N:UUID]` / `[b12]` tokens.
enum VikReplyText {
    static let scheme = "wimm-hud"

    /// `noteLabel` returns a label for a note the HUD can open, or nil.
    static func attributed(_ text: String, noteLabel: (String) -> String?) -> AttributedString {
        let token = #/\[(?:(D\d+|b\d+)|N:([A-Za-z0-9-]+))\]/#
        var out = AttributedString()
        var rest = text[...]
        while let match = rest.firstMatch(of: token) {
            out += AttributedString(String(rest[..<match.range.lowerBound]))
            var chip: AttributedString
            if let block = match.output.1 {
                chip = AttributedString(String(block))
                chip.link = URL(string: "\(scheme)://doc/\(block)")
            } else {
                let id = String(match.output.2 ?? "")
                let label = noteLabel(id)
                chip = AttributedString(label ?? "заметка")
                if label != nil { chip.link = URL(string: "\(scheme)://note/\(id)") }
                else { chip.foregroundColor = .secondary }
            }
            chip.font = .system(size: 10.5, weight: .semibold, design: .rounded)
            out += chip
            rest = rest[match.range.upperBound...]
        }
        out += AttributedString(String(rest))
        return out
    }
}
