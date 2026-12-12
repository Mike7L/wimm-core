#if os(iOS)
import SwiftUI
import WimmInfrastructure

/// Screen 7: one sheet instead of the old header buttons. Private mode on top,
/// tiles for the queue, iCloud and the document, then the existing settings.
struct StatusSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var privateMode = PrivateMode.isEnabled
    @State private var documentPublishedAt: Date?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    privateModeCard
                    HStack(spacing: 8) {
                        NavigationLink {
                            ProcessingQueueView(queue: appState.processingQueue)
                        } label: {
                            QueueTile(queue: appState.processingQueue)
                        }
                        .buttonStyle(.plain)
                        tile(title: L10n.iOS.Status.iCloud,
                             value: appState.lastSyncAt.map(time) ?? "—",
                             detail: appState.lastSyncFailed ? L10n.iOS.Status.syncFailed
                                 : (appState.lastSyncAt == nil ? L10n.iOS.Status.notSyncedYet : L10n.iOS.Status.synced),
                             detailColor: appState.lastSyncFailed ? WimmTheme.cinnabar : WimmTheme.changeNew)
                        tile(title: L10n.iOS.Status.document,
                             value: documentPublishedAt.map(time) ?? "—",
                             detail: documentPublishedAt == nil ? L10n.iOS.Status.notSyncedYet
                                 : L10n.iOS.Status.documentFromMac,
                             detailColor: WimmTheme.secondaryText)
                    }

                    Text(L10n.iOS.Status.settings)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WimmTheme.secondaryText)
                        .textCase(.uppercase)
                        .padding(.horizontal, 4)
                        .padding(.top, 6)
                    NavigationLink {
                        PhoneRelaySettings()
                    } label: {
                        Label("Удалённый поиск (MCP)", systemImage: "iphone.radiowaves.left.and.right")
                            .padding(12)
                    }
                    NavigationLink {
                        ModelSettingsView()
                    } label: {
                        HStack {
                            Text(L10n.iOS.Status.modelsAndKeys)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(WimmTheme.secondaryText)
                        }
                        .font(.system(size: 15))
                        .foregroundStyle(WimmTheme.graphite)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 46)
                        .background(WimmTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            .background(WimmTheme.paper)
            .navigationTitle(L10n.iOS.Status.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.Common.done) { dismiss() }
                }
            }
        }
        .task {
            documentPublishedAt = await Task.detached { PersonalDocumentSnapshotCache().info?.publishedAt }.value
        }
    }

    private var privateModeCard: some View {
        let fg = privateMode ? Color.white : WimmTheme.graphite
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.iOS.Status.privateMode)
                    .font(.system(size: 16, weight: .bold))
                Text(privateMode ? L10n.iOS.Status.privateModeOn : L10n.iOS.Status.privateModeOff)
                    .font(.system(size: 12))
                    .opacity(0.85)
            }
            .foregroundStyle(fg)
            Spacer()
            Toggle(L10n.iOS.Status.privateMode, isOn: $privateMode)
                .labelsHidden()
                .tint(WimmTheme.changeNew)
        }
        .padding(14)
        .background(privateMode ? WimmTheme.rgb(0x111315) : WimmTheme.card,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onChange(of: privateMode) { _, enabled in
            PrivateMode.setStored(enabled)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated))
    }

    private func tile(title: String, value: String, detail: String, detailColor: Color) -> some View {
        StatusTile(title: title, value: value) {
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(detailColor)
                .lineLimit(1)
        }
    }
}

private struct QueueTile: View {
    @ObservedObject var queue: ProcessingQueue

    var body: some View {
        StatusTile(title: L10n.iOS.Queue.title,
                   value: queue.activeCount == 0 ? "0" : L10n.iOS.Status.queueValue(queue.activeCount,
                                                                                   running: queue.isRunning)) {
            Capsule()
                .fill(WimmTheme.selectedTab)
                .frame(height: 4)
                .overlay(alignment: .leading) {
                    if queue.isRunning {
                        ProgressView().progressViewStyle(.linear).tint(WimmTheme.graphite)
                    }
                }
        }
    }
}

private struct StatusTile<Detail: View>: View {
    let title: String
    let value: String
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .foregroundStyle(WimmTheme.secondaryText)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 17, weight: .bold, design: .monospaced))
                .foregroundStyle(WimmTheme.graphite)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            detail()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WimmTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
#endif
