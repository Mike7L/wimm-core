import AppKit
import SwiftUI
import WimmDomain
import WimmInfrastructure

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
    let source: LibraryNote?
    let recentNotes: RecentNotes
    @Binding var expandedRequest: String?
    let onOpenNote: (URL) -> Void
    let onOpenDocument: () -> Void
    let copyText: (String) -> Void

    var previous: HUDDialogue.Turn? = nil
    var elapsed: String? = nil

    var body: some View {
        let listening = previous == nil && vik.phase == .listening
        let question = previous?.question ?? vik.request
        let answer = previous?.answer ?? vik.answer
        let finished = previous != nil || (vik.phase == .idle && !answer.isEmpty)
        let collapsed = finished && expandedRequest != question && source != nil
            && recentNotes.notes.last?.id != source?.id
        let saved = previous?.saved ?? vik.savedReply
        VStack(alignment: .leading, spacing: 5) {
            if listening || (!question.isEmpty && (previous != nil || vik.requestOrigin != .automatic)) {
                HUDDialogueCard(user: true) {
                    if listening {
                        Circle().fill(.red).frame(width: 7, height: 7)
                        if let elapsed { Text(elapsed).monospacedDigit() }
                        controls
                    } else if let source {
                        Text(source.date.formatted(.dateTime.hour().minute()))
                        Button { onOpenNote(source.fileURL) } label: { Image(systemName: "waveform") }
                            .help("Открыть заметку")
                            .contextMenu {
                                Button("Открыть заметку") { onOpenNote(source.fileURL) }
                                if let text = source.shownText {
                                    Button("Скопировать текст заметки") { copyText(text) }
                                }
                                Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([source.fileURL]) }
                            }
                    }
                    if !listening {
                        Button { copyText(question) } label: { Image(systemName: "doc.on.doc") }
                            .help("Скопировать вопрос")
                    }
                } content: {
                    Text(verbatim: question.isEmpty ? "Слушаю…" : question)
                        .lineLimit(collapsed ? 2 : nil)
                }
            }
            if !listening {
                HUDDialogueCard(user: false) {
                    if previous == nil && (!finished || vik.answerWait != nil) {
                        Text(vik.status).lineLimit(2)
                    }
                    if previous == nil && vik.isResponding {
                        controls
                    } else {
                        if finished {
                            Button { copyText(answer) } label: { Image(systemName: "doc.on.doc") }
                                .help("Скопировать ответ")
                        }
                        if let saved {
                            Button { NSWorkspace.shared.open(saved) } label: { Image(systemName: "arrow.up.forward.square") }
                                .help("Открыть сохранённый ответ")
                        }
                        if previous == nil {
                            Button { vik.dismiss() } label: { Image(systemName: "xmark") }
                                .help("Убрать ответ из ленты")
                        }
                    }
                } content: {
                    if !answer.isEmpty {
                        Text(VikReplyText.attributed(answer, noteLabel: vikNoteLabel))
                            .lineLimit(collapsed ? 2 : nil)
                            .environment(\.openURL, OpenURLAction { url in
                                openVikReference(url)
                                return .handled
                            })
                    }
                    if collapsed {
                        Button("Показать целиком") { expandedRequest = question }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    if previous == nil, let error = vik.errorMessage {
                        Text(error).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if vik.phase == .listening, !vik.request.isEmpty {
            Button { vik.sendNow() } label: { Image(systemName: "paperplane.fill") }
                .help("Отправить запрос Алёне")
        }
        Button { vik.cancel() } label: { Image(systemName: "stop.circle") }
            .help("Остановить Алёну")
    }

    private func vikNote(id: String) -> LibraryNote? {
        recentNotes.notes.first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }
    }

    private func vikNoteLabel(_ id: String) -> String? {
        vikNote(id: id).map { "заметка \($0.date.formatted(.dateTime.hour().minute()))" }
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


/// Only the HUD retains these pairs. Nothing is read from disk or added to model context.
struct HUDDialogue {
    struct Turn: Equatable {
        let source: URL
        let question: String
        let answer: String
        let saved: URL
    }

    private var turns: [Turn] = []

    mutating func remember(_ turn: Turn) {
        turns.removeAll { $0.source == turn.source }
        turns.append(turn)
        if turns.count > 3 { turns.removeFirst() }
    }

    func previous(for file: URL, current: URL?) -> Turn? {
        turns.filter { $0.source != current }.suffix(2).first { $0.source == file }
    }
}

private struct HUDDialogueCard<Actions: View, Content: View>: View {
    let user: Bool
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let content: () -> Content

    var body: some View {
        let tint = user ? Color.teal : Color.accentColor
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(user ? "Миша" : "Алёна").foregroundStyle(tint).fixedSize()
                Spacer(minLength: 0)
                actions()
            }
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
            content().textSelection(.enabled)
        }
        .font(.system(size: 12, weight: .medium, design: .rounded))
        .buttonStyle(.plain)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
    }
}
