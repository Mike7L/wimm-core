#if os(iOS)
import SwiftUI
import WimmDocumentUI
import WimmInfrastructure

/// A paragraph a reply is aimed at (screens 8 and 9 open screen 10 with it).
struct ReplyTarget: Identifiable {
    let block: PersonalDocument.Block
    let document: PersonalDocument
    var id: Int { block.id }
}

/// Screen 10: reactions and "Ответить голосом" for one paragraph. A reaction
/// is a short text note, a voice reply the recording screen; both carry the
/// paragraph as their `origin`. The document itself never changes here.
struct ParagraphReplySheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let target: ReplyTarget
    let docName: String
    @State private var saved: DocumentReaction?
    @State private var errorMessage: String?

    private var path: [String] { target.document.headings(around: target.block.id).map(\.title) }

    private func anchor() async throws -> DocumentReplyAnchor {
        try await DocumentReplyAnchor(block: target.block, in: target.document, docName: docName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !path.isEmpty {
                Text(path.joined(separator: " › "))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WimmTheme.secondaryText)
                    .lineLimit(1)
            }
            Text(DocumentReplyAnchor.plainText(DocumentFeed.readingMarkdown(target.block.markdown)))
                .font(.system(size: 15))
                .foregroundStyle(WimmTheme.graphite)
                .lineLimit(4)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(DocumentReaction.allCases, id: \.rawValue) { reaction in
                    Button { Task { await react(reaction) } } label: {
                        VStack(spacing: 3) {
                            Text(reaction.emoji).font(.system(size: 22))
                            Text(L10n.iOS.Reply.reaction(reaction.rawValue))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(WimmTheme.graphite)
                        }
                        .frame(maxWidth: .infinity, minHeight: 58)
                        .background(saved == reaction ? WimmTheme.selectedTab : WimmTheme.card,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(WimmTheme.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(saved != nil)
                }
            }

            Button {
                Task { @MainActor in
                    do {
                        let anchor = try await anchor()
                        dismiss()
                        // One presentation at a time: let the sheet go before the recording screen.
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        appState.startVoiceReply(anchor)
                    } catch { errorMessage = error.localizedDescription }
                }
            } label: {
                Label(L10n.iOS.Reply.voice, systemImage: "mic.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(WimmTheme.cinnabar, in: Capsule())
            }
            .buttonStyle(.plain)

            if saved != nil {
                Text(L10n.iOS.Reply.saved)
                    .font(.system(size: 13))
                    .foregroundStyle(WimmTheme.changeNew)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(20)
        .background(WimmTheme.paper)
        .presentationDetents([.height(400), .large])
        .presentationDragIndicator(.visible)
        .alert(L10n.PersonalDocument.title, isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button(L10n.Common.ok, role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
    }

    /// The reaction note: the emoji and its label; the anchor tells the
    /// secretary which paragraph and what the reaction asks for.
    private func react(_ reaction: DocumentReaction) async {
        do {
            let text = "\(reaction.emoji) \(L10n.iOS.Reply.reaction(reaction.rawValue))"
            _ = try await appState.createTextNote(text, anchor: anchor().reacting(reaction))
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation { saved = reaction }
            try? await Task.sleep(for: .seconds(0.9))
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
#endif
