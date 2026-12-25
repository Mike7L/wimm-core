#if os(iOS)
import SwiftUI
import WimmDomain
import WimmInfrastructure

/// Screen 6: deleted notes, as rows of the notes list, by the day they were
/// deleted. "Восстановить" brings a note back here and on the other devices
/// (`NoteTrash.restore`). There is no "delete for good".
struct TrashListView: View {
    @EnvironmentObject var appState: AppState
    @State private var groups: [TrashDayGroup] = []
    @State private var isLoading = true
    @State private var isRecording = false
    @State private var problem: String?
    @State private var restoring: Set<URL> = []
    @State private var showsRestored = false
    @State private var failed = false

    var body: some View {
        List {
            ForEach(groups) { group in
                Section {
                    ForEach(group.items) { item in
                        HStack(spacing: 12) {
                            NoteRow(recording: item.recording)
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
            } else if let problem {
                ContentUnavailableView(problem, systemImage: "exclamationmark.triangle")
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
        .onReceive(appState.audioRecorder.$isRecording) { isRecording = $0 }
        .task(id: isRecording) { await load() }
    }

    @Environment(\.dismiss) private var dismiss
    private func dismissToList() { dismiss() }

    private func load() async {
        // Reading the whole Trash would load the phone beside a recording: it comes after it.
        if appState.isCapturing {
            if groups.isEmpty { (problem, isLoading) = (L10n.iOS.Secretary.recordingFirst, false) }
            return
        }
        problem = nil
        isLoading = groups.isEmpty
        do {
            groups = try await TrashDayGroup.load(with: appState.core)
        } catch {
            if Task.isCancelled { return }
            if groups.isEmpty { problem = error.localizedDescription }
        }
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

    /// Every deleted note, by the day it was deleted. Reads all of them; a cancelled task stops between two steps.
    static func load(with core: RustCore?) async throws -> [TrashDayGroup] {
        let view = try LibraryView(core: core, folder: .trash)
        let folder = FileStore.trashDirectory()
        var items: [String: TrashItem] = [:], ask = LibraryView.Ask.all, left = 0
        repeat {
            try Task.checkCancellation()
            let answer = try await view.look(ask)
            for row in answer.rows {
                let recording = Recording(row, in: folder)
                items[row.file] = TrashItem(url: recording.fileURL, deletedAt: row.trashedAt ?? row.date, recording: recording)
            }
            for file in answer.gone { items[file] = nil }
            (ask, left) = (.step, answer.left)
        } while left > 0
        return Dictionary(grouping: items.values) { Calendar.current.startOfDay(for: $0.deletedAt) }
            .sorted { $0.key > $1.key }
            .map { day, items in
                TrashDayGroup(id: day, items: items.sorted {
                    $0.deletedAt == $1.deletedAt ? Recording.precedes($0.recording, $1.recording) : $0.deletedAt > $1.deletedAt
                })
            }
    }
}
#endif
