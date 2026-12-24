import SwiftUI
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure
import WimmSecretary

// The secretary's questions and unread paragraph changes as cards: inline in
// the document panel (questions with a `[Q…]` marker or a cited source, the
// change behind a 📝 marker) and in the secretary window (questions without a
// place, answered ones). Both read the one `StudioInboxModel` of the window.

/// A question's `S…` source as a library note: the document's own link
/// first, then the workspace source registry.
@MainActor
enum StudioQuestionSource {
    static func note(_ id: String, document: PersonalDocument, documentURL: URL,
                     recentNotes: RecentNotes, core: RustCore? = StudioNoteWriter.core) async -> StudioLibraryNote? {
        let base = documentURL.deletingLastPathComponent()
        await recentNotes.waitUntilLoaded()
        if let target = document.references[id],
           let url = URL(string: target, relativeTo: base)?.absoluteURL,
           let note = StudioNoteLink.resolve(url, in: recentNotes.notesByURLPath) {
            return note
        }
        let target = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let core, let data = try? SecretaryContext.registry(document: documentURL, references: [id], limit: 1, core: core),
                  let result = try? JSONDecoder().decode(Lookup.self, from: data) else { return nil }
            return result.sources.first { $0.source_id == id }?.path
        }.value
        guard let target, let url = URL(string: target, relativeTo: base)?.absoluteURL else { return nil }
        return StudioNoteLink.resolve(url, in: recentNotes.notesByURLPath)
            ?? recentNotes.notesByMetadataName[url.lastPathComponent]
    }

    private struct Lookup: Decodable {
        struct Source: Decodable {
            let source_id: String
            let path: String
        }

        let sources: [Source]
    }
}

private extension View {
    func rowStyle() -> some View {
        padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
    }
}

private func plain(_ markdown: String, keepCitations: Bool = false) -> String {
    var text = markdown
    if !keepCitations {
        text = text.replacingOccurrences(of: #"\[S\d+(?:,\s*S\d+)*\]"#, with: "", options: .regularExpression)
    }
    for pattern in ["^#+\\s*", "\\*\\*", "(?<!\\w)_|_(?!\\w)", "`"] {
        text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }
    text = text.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
    return text.split(whereSeparator: \.isNewline).joined(separator: " ")
}


struct StudioQuestionCard: View {
    let inbox: StudioInboxModel
    let question: StudioInbox.Question
    var answered = false
    var inline = false
    let onOpenSource: (String) -> Void
    let onAnswered: (URL) -> Void
    var onReveal: (() -> Void)?

    @State private var expanded = false
    @State private var editing = false
    @FocusState private var focused: Bool

    var body: some View {
        let showsFullText = inline || expanded || editing
        let draft = Binding(
            get: { inbox.answerDrafts[question.number, default: ""] },
            set: { inbox.answerDrafts[question.number] = $0 }
        )
        VStack(alignment: .leading, spacing: 6) {
            if showsFullText {
                HStack(alignment: .top, spacing: 6) {
                    if expanded && !inline && !editing {
                        Button { expanded = false } label: { questionNumber }
                            .buttonStyle(.plain)
                            .help("Свернуть вопрос")
                    } else {
                        questionNumber
                    }
                    Text(linkedQuestionText)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.openURL, OpenURLAction { url in
                            guard url.scheme == "wimm-source", let id = url.host,
                                  question.sources.contains(id) else { return .discarded }
                            onOpenSource(id)
                            return .handled
                        })
                }
            } else {
                Button { expanded = true } label: {
                    HStack(alignment: .top, spacing: 6) {
                        questionNumber
                        Text(plain(question.text)).font(.system(size: 12)).lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Раскрыть вопрос")
            }
            if !question.sources.isEmpty && !answered && !showsFullText {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(question.sources, id: \.self) { id in
                            Button(id) { onOpenSource(id) }.buttonStyle(.link).font(.system(size: 11))
                                .help("Открыть источник")
                        }
                    }
                }
                .accessibilityLabel("Источники")
            }
            if answered {
                if expanded {
                    Text(inbox.seen.answers?[question.number]?.text ?? "Ответ был сохранён отдельной заметкой.")
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    if let onReveal {
                        Button("К абзацу", action: onReveal).buttonStyle(.link).font(.system(size: 11))
                    }
                }
            } else if editing {
                TextField("Ответ на Q\(question.number)", text: draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12)).lineLimit(2...6)
                    .focused($focused)
                    .onAppear { focused = true }
                HStack {
                    Button("Свернуть ответ") { editing = false }.controlSize(.small)
                    Spacer()
                    Button("Сохранить ответ") {
                        if let url = inbox.answer(question, text: draft.wrappedValue) {
                            editing = false
                            onAnswered(url)
                        }
                    }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(focused ? .init(.return, modifiers: .command) : nil)
                }
                if let error = inbox.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } else {
                if let options = question.options { optionButtons(options, detailed: showsFullText) }
                HStack {
                    if question.options != nil, let error = inbox.errorMessage {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                    Spacer()
                    Button(draft.wrappedValue.isEmpty ? (question.options == nil ? "Ответить" : "Свой ответ") : "Продолжить ответ") { editing = true }
                        .controlSize(.small)
                }
            }
        }
        .rowStyle()
    }

    /// One tap saves the answer note; the recommended option leads with its reason.
    @ViewBuilder
    private func optionButtons(_ options: [SecretaryReviewQueue.Option], detailed: Bool) -> some View {
        ForEach(options, id: \.key) { option in
            let recommended = option.key == question.recommend
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    if let url = inbox.answer(question, option: option) { onAnswered(url) }
                } label: {
                    Text("\(option.key)) \(plain(option.label))" + (recommended ? " · рекомендую" : ""))
                        .font(.system(size: 12, weight: recommended ? .semibold : .regular))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered).controlSize(.small)
                .tint(recommended ? Color.accentColor : nil)
                .help("Ответить на Q\(question.number): вариант \(option.key)")
                if recommended, let why = question.why {
                    Text(plain(why)).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if detailed {
                    ForEach(option.pros ?? [], id: \.self) { optionNote("+ " + plain($0)) }
                    ForEach(option.cons ?? [], id: \.self) { optionNote("− " + plain($0)) }
                }
            }
        }
    }

    private func optionNote(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.leading, 8)
    }

    private var questionNumber: some View {
        Text("Q\(question.number)").font(.system(size: 11, weight: .bold)).monospacedDigit()
            .foregroundStyle(answered ? Color.secondary : Color.accentColor)
    }

    private var linkedQuestionText: AttributedString {
        let text = plain(question.text, keepCitations: true)
        let pattern = #/\bS\d+\b/#
        var result = AttributedString()
        var start = text.startIndex
        for match in text.matches(of: pattern) {
            result += AttributedString(String(text[start..<match.range.lowerBound]))
            let id = String(match.output)
            var citation = AttributedString(id)
            if question.sources.contains(id) {
                citation.link = URL(string: "wimm-source://\(id)")
            }
            result += citation
            start = match.range.upperBound
        }
        result += AttributedString(String(text[start...]))
        return result
    }
}


struct StudioChangeCard: View {
    let change: StudioInbox.Change
    let onSeen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(change.kind == .added ? "Добавлено" : "Прежний текст")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let previous = change.previous {
                Text(plain(previous))
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Button("Прочитано", action: onSeen).controlSize(.small)
        }
        .rowStyle()
    }
}
