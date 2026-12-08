#if os(iOS)
import SwiftUI
import WimmDocumentUI
import WimmInfrastructure
import WimmSecretary

/// Screen 9, "Лента": the secretary's open questions, then the paragraphs
/// changed since the phone last read the document.
struct FeedView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var feed: DocumentFeedModel
    @ObservedObject private var secretary = IOSSecretaryModel.shared
    @AppStorage(IOSSecretarySettings.enabledKey) private var secretaryEnabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var replyTarget: ReplyTarget?
    @State private var lastAnswer: (number: Int, id: UUID)?
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if secretaryEnabled {
                    SecretaryCard(model: secretary, isRecording: appState.isRecording)
                }
                if !feed.questions.isEmpty {
                    sectionTitle(L10n.iOS.Feed.questions)
                    ForEach(feed.questions) { question in
                        QuestionCard(question: question, onOption: { option in
                            Task { await answer(question, option) }
                        }, onVoice: {
                            appState.startVoiceReply(DocumentReplyAnchor(question: question))
                        })
                    }
                }
                if !feed.changes.isEmpty {
                    sectionTitle(L10n.iOS.Feed.changes)
                    ForEach(feed.changes) { change in
                        ChangeCard(change: change, path: feed.paths[change.blockID] ?? [],
                                   onRead: { withAnimation { feed.markRead(change) } },
                                   onOpen: { open(change) })
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(WimmTheme.paper)
        .navigationTitle(L10n.iOS.Tabs.feed)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await secretary.refresh(exchange: true)
            await feed.reload(refresh: true)
        }
        .overlay {
            if feed.questions.isEmpty && feed.changes.isEmpty && !feed.isRefreshing && !secretaryEnabled {
                ContentUnavailableView(feed.document == nil ? L10n.iOS.Feed.noDocument : L10n.iOS.Feed.empty,
                                       systemImage: "tray")
            }
        }
        .overlay(alignment: .bottom) { toast }
        .sheet(item: $replyTarget) { target in
            ParagraphReplySheet(target: target, docName: feed.docName, path: feed.paths[target.block.id] ?? [])
                .environmentObject(appState)
        }
        .alert(L10n.iOS.Tabs.feed, isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button(L10n.Common.ok, role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        // The cloud copies are fetched by every sync (which reloads the feed) and by
        // pull-to-refresh; opening the tab or returning to the app reads the cache.
        .task {
            await feed.reload(refresh: false)
            await secretary.refresh(exchange: true, skipExchangeWithin: IOSSecretaryModel.tabExchangeInterval)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await feed.reload(refresh: false) } }
        }
        // A pass made here, or a newer copy from the Mac, changed the document this screen shows.
        .onChange(of: secretary.documentRevision) { _, _ in
            Task { await feed.reload(refresh: false) }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(WimmTheme.secondaryText)
            .textCase(.uppercase)
            .padding(.horizontal, 4)
            .padding(.top, 6)
    }

    private func open(_ change: StudioInbox.Change) {
        guard let document = feed.document, let block = feed.block(change.blockID) else { return }
        replyTarget = ReplyTarget(block: block, document: document)
    }

    private func answer(_ question: SecretaryReviewQueue.Question, _ option: SecretaryReviewQueue.Option) async {
        do {
            guard try await feed.answer(question, option: option, appState: appState) != nil else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            let shown = (question.number, UUID())
            withAnimation { lastAnswer = shown }
            try? await Task.sleep(for: .seconds(6))
            if lastAnswer?.id == shown.1 { withAnimation { lastAnswer = nil } }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private var toast: some View {
        if let lastAnswer {
            HStack {
                Text(L10n.iOS.Feed.answered(lastAnswer.number))
                    .font(.system(size: 14))
                Spacer()
                Button(L10n.iOS.Feed.undo) {
                    let number = lastAnswer.number
                    withAnimation { self.lastAnswer = nil }
                    Task { await feed.undoAnswer(number, appState: appState) }
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 14)
                .frame(height: 38)
                .background(WimmTheme.rgb(0x2C3035), in: Capsule())
            }
            .foregroundStyle(.white)
            .padding(.leading, 18)
            .padding(.trailing, 8)
            .frame(height: 52)
            .background(WimmTheme.rgb(0x111315), in: Capsule())
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private struct QuestionCard: View {
    let question: SecretaryReviewQueue.Question
    let onOption: (SecretaryReviewQueue.Option) -> Void
    let onVoice: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Q\(question.number)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(WimmTheme.cobalt)
                Text(question.text)
                    .font(.system(size: 15))
                    .foregroundStyle(WimmTheme.graphite)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let options = question.options {
                VStack(spacing: 6) {
                    ForEach(options, id: \.key) { option in
                        Button { onOption(option) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(option.key + ")")
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                Text(option.label)
                                    .font(.system(size: 14))
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                                if question.recommend == option.key {
                                    Text(L10n.iOS.Feed.recommended)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(WimmTheme.cobalt)
                                }
                            }
                            .foregroundStyle(WimmTheme.graphite)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(WimmTheme.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(question.recommend == option.key ? WimmTheme.cobalt.opacity(0.5)
                                              : WimmTheme.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let why = question.why {
                    Text(why)
                        .font(.system(size: 12))
                        .foregroundStyle(WimmTheme.secondaryText)
                }
            }
            Button(action: onVoice) {
                Label(L10n.iOS.Reply.voice, systemImage: "mic")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WimmTheme.cinnabar)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WimmTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct ChangeCard: View {
    let change: StudioInbox.Change
    let path: [String]
    let onRead: () -> Void
    let onOpen: () -> Void
    @State private var showsPrevious = false

    private var stripe: Color { change.kind == .added ? WimmTheme.changeNew : WimmTheme.changeEdited }

    var body: some View {
        HStack(spacing: 0) {
            stripe.frame(width: 4)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(change.kind == .added ? L10n.iOS.Feed.added : L10n.iOS.Feed.edited)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(stripe)
                    if !path.isEmpty {
                        Text(path.joined(separator: " › "))
                            .font(.system(size: 11))
                            .foregroundStyle(WimmTheme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Text(DocumentText.reading(change.text))
                    .font(.system(size: 15))
                    .lineSpacing(3)
                    .foregroundStyle(WimmTheme.graphite)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onOpen)
                if showsPrevious, let previous = change.previous {
                    Text(DocumentText.reading(previous))
                        .font(.system(size: 13))
                        .foregroundStyle(WimmTheme.secondaryText)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WimmTheme.paper, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                HStack {
                    if change.previous != nil {
                        Button {
                            withAnimation { showsPrevious.toggle() }
                        } label: {
                            Text(L10n.iOS.Feed.was + (showsPrevious ? "" : "…"))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(WimmTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    Button(action: onRead) {
                        Text(L10n.iOS.Feed.markRead)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WimmTheme.graphite)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background(WimmTheme.selectedTab, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
        }
        .background(WimmTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// Inline Markdown of one block, as the document tab shows it. Rows are built
/// again on every body pass and scroll; the parse is kept per block text, as
/// the Mac's `DocumentRenderCache` does.
@MainActor
enum DocumentText {
    private final class Box {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 512
        return cache
    }()

    static func attributed(_ markdown: String) -> AttributedString {
        let key = "a\u{0}" + markdown
        if let hit = cache.object(forKey: key as NSString) { return hit.value }
        let value = parse(markdown)
        cache.setObject(Box(value), forKey: key as NSString)
        return value
    }

    /// A block's text for reading (`DocumentFeed.readingMarkdown`: no markers), parsed.
    static func reading(_ markdown: String) -> AttributedString {
        let key = "r\u{0}" + markdown
        if let hit = cache.object(forKey: key as NSString) { return hit.value }
        let value = parse(DocumentFeed.readingMarkdown(markdown))
        cache.setObject(Box(value), forKey: key as NSString)
        return value
    }

    private static func parse(_ markdown: String) -> AttributedString {
        (try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(markdown)
    }
}
#endif
