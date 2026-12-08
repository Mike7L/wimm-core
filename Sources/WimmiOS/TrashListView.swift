#if os(iOS)
import SwiftUI
import WimmDomain
import WimmInfrastructure

/// Screen 6: deleted notes, as rows of the notes list, by the day they were
/// deleted. "Восстановить" brings a note back here and on the other devices
/// (`NoteTrash.restore` → `markRestored`). There is no "delete for good".
struct TrashListView: View {
    @EnvironmentObject var appState: AppState
    @State private var groups: [TrashDayGroup] = []
    @State private var isLoading = true
    @State private var restoring: Set<URL> = []
    @State private var showsRestored = false
    @State private var failed = false

    var body: some View {
        List {
            ForEach(groups) { group in
                Section {
                    ForEach(group.items) { item in
                        HStack(spacing: 12) {
                            NoteRow(recording: item.recording, facets: item.facets)
                            Button {
                                Task { await restore(item) }
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(WimmTheme.cobalt)
                                    .frame(width: 44, height: 44)
                                    .background(WimmTheme.card, in: Circle())
                                    .overlay(Circle().strokeBorder(WimmTheme.hairline, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(restoring.contains(item.url))
                            .accessibilityLabel(L10n.iOS.Trash.restore)
                        }
                        .listRowBackground(WimmTheme.card)
                    }
                } header: {
                    Text(group.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WimmTheme.secondaryText)
                        .textCase(.uppercase)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(WimmTheme.paper)
        .navigationTitle(L10n.iOS.Trash.title)
        .overlay {
            if isLoading {
                ProgressView()
            } else if groups.isEmpty {
                ContentUnavailableView(L10n.iOS.Trash.empty, systemImage: "trash")
            }
        }
        .overlay(alignment: .bottom) {
            if showsRestored {
                HStack {
                    Text(L10n.iOS.Trash.restored)
                        .font(.system(size: 14))
                    Spacer()
                    Button(L10n.iOS.Trash.show) {
                        appState.rootTab = .notes
                        dismissToList()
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
        .alert(L10n.iOS.Trash.restoreFailed, isPresented: $failed) {
            Button(L10n.Common.ok, role: .cancel) {}
        }
        .task { await load() }
    }

    @Environment(\.dismiss) private var dismiss
    private func dismissToList() { dismiss() }

    private func load() async {
        let loaded = await Task.detached(priority: .userInitiated) { TrashDayGroup.load() }.value
        groups = loaded
        isLoading = false
    }

    private func restore(_ item: TrashItem) async {
        restoring.insert(item.url)
        defer { restoring.remove(item.url) }
        guard await appState.restoreFromTrash(item.url) != nil else {
            failed = true
            return
        }
        withAnimation {
            groups = groups.compactMap { group in
                let items = group.items.filter { $0.url != item.url }
                return items.isEmpty ? nil : TrashDayGroup(id: group.id, items: items)
            }
            showsRestored = true
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        try? await Task.sleep(for: .seconds(4))
        withAnimation { showsRestored = false }
    }
}

struct TrashItem: Identifiable, Sendable {
    var id: URL { url }
    let url: URL
    let deletedAt: Date
    let recording: Recording
    let facets: RecordingFacets
}

struct TrashDayGroup: Identifiable, Sendable {
    /// Start of the day the notes were deleted.
    let id: Date
    let items: [TrashItem]

    var title: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(id) { return L10n.iOS.Trash.deletedToday }
        if calendar.isDateInYesterday(id) { return L10n.iOS.Trash.deletedYesterday }
        return L10n.iOS.Trash.deletedOn(id.formatted(.dateTime.day().month(.wide)))
    }

    /// One sidecar parse per note: the dates, the duration, the text and the
    /// facets all come from the same dictionary.
    static func load() -> [TrashDayGroup] {
        let files = TrashTombstoneBackfill.trashedNotes(in: FileStore.trashDirectory())
        let dates = ISO8601DateFormatter()
        let items = files.map { url -> TrashItem in
            let sidecarURL = FileStore.metadataURL(forRecordingURL: url)
            let sidecar = (try? Data(contentsOf: sidecarURL))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            let fileDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let deletedAt = (sidecar["trashedAt"] as? String).flatMap { dates.date(from: $0) }
                ?? fileDate ?? .distantPast
            // `RecordingMetadata`'s own keys, read from the dictionary above.
            let timestamp = (sidecar["timestamp"] as? String).flatMap { dates.date(from: $0) }
            let duration = (sidecar["duration"] as? Double) ?? 0
            let body = NoteContent.load(anchor: url, sidecar: sidecar).body ?? ""
            let preview = String(body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
            let facets = RecordingFacets.read(url, sidecar: sidecar)
            let recording = Recording(
                id: url.lastPathComponent, fileURL: url,
                timestamp: timestamp ?? fileDate ?? deletedAt,
                durationSeconds: duration, note: nil, titlePreview: preview, facets: facets)
            return TrashItem(url: url, deletedAt: deletedAt, recording: recording, facets: facets)
        }
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: items) { calendar.startOfDay(for: $0.deletedAt) }
        return byDay.keys.sorted(by: >).map { day in
            TrashDayGroup(id: day, items: (byDay[day] ?? []).sorted { $0.deletedAt > $1.deletedAt })
        }
    }
}
#endif
