import SwiftUI
import WimmDomain
import WimmInfrastructure

/// The note list's content: the library, newest first, in day groups, narrowed
/// to one kind (`NoteContent`). Pure, so it is built off the main actor.
struct StudioNoteList: Sendable, Equatable {
    enum Filter: String, CaseIterable, Identifiable, Sendable {
        case all, audio, text, image, pdf, document

        var id: String { rawValue }

        /// Nil: every kind.
        var kind: NoteContent.Kind? { NoteContent.Kind(rawValue: rawValue) }

        var title: String {
            switch self {
            case .all: "Все"
            case .audio: "Голос"
            case .text: "Текст"
            case .image: "Фото"
            case .pdf: "PDF"
            case .document: "Файлы"
            }
        }

        var systemImage: String { kind.map(StudioNoteLabel.icon) ?? "square.stack" }

        func includes(_ note: StudioLibraryNote) -> Bool { kind.map { note.contentKind == $0 } ?? true }
    }

    /// The secretary's mark on a note (`AgentMarkStore`, keyed by file name), or
    /// whether the document cites it. Only shows what is recorded; it sets nothing.
    enum Mark: String, CaseIterable, Identifiable, Sendable {
        case all, unmarked, pending, applied, noise, failed, cited

        var id: String { rawValue }

        /// Nil for the choices that need no marks file.
        var status: AgentMarkStore.Mark.Status? {
            switch self {
            case .pending: .pending
            case .applied: .applied
            case .noise: .noise
            case .failed: .failed
            case .all, .unmarked, .cited: nil
            }
        }

        var needsMarks: Bool { status != nil || self == .unmarked }

        var title: String {
            switch self {
            case .all: "Любая отметка"
            case .unmarked: "Без отметки"
            case .pending: "Ждёт"
            case .applied: "Встроено"
            case .noise: "Шум"
            case .failed: "Ошибка"
            case .cited: "В документе"
            }
        }

        var systemImage: String {
            switch self {
            case .all: "tag"
            case .unmarked: "circle.dashed"
            case .pending: "clock"
            case .applied: "checkmark.circle"
            case .noise: "speaker.slash"
            case .failed: "exclamationmark.triangle"
            case .cited: "doc.text"
            }
        }

        /// `marks`: status by note file name. `cited`: sidecar names the document cites.
        func includes(_ note: StudioLibraryNote, marks: [String: AgentMarkStore.Mark.Status],
                      cited: Set<String>) -> Bool {
            switch self {
            case .all: return true
            case .unmarked: return marks[note.fileURL.lastPathComponent] == nil
            case .cited: return note.metadataURL.map { cited.contains($0.lastPathComponent) } ?? false
            case .pending, .applied, .noise, .failed:
                return marks[note.fileURL.lastPathComponent] == status
            }
        }
    }

    struct Day: Identifiable, Sendable, Equatable {
        /// Start of the day; also the section's id.
        let start: Date
        /// Newest first.
        let notes: [StudioLibraryNote]
        var id: Date { start }
    }

    /// Newest day first.
    let days: [Day]
    var count: Int { days.reduce(0) { $0 + $1.notes.count } }

    /// `notes` in `RecentNotes.allNotes` order (oldest first). `only` (note
    /// file names) replaces the kind and mark filters: a named set is shown whole.
    init(notes: [StudioLibraryNote], filter: Filter, mark: Mark = .all,
         marks: [String: AgentMarkStore.Mark.Status] = [:], cited: Set<String> = [],
         only: Set<String>? = nil, calendar: Calendar = .current) {
        var days: [Day] = []
        var current: (start: Date, notes: [StudioLibraryNote])?
        for note in notes.reversed() where only.map({ $0.contains(note.fileURL.lastPathComponent) })
            ?? (filter.includes(note) && mark.includes(note, marks: marks, cited: cited)) {
            let start = calendar.startOfDay(for: note.absoluteDate)
            if current?.start == start {
                current?.notes.append(note)
            } else {
                if let current { days.append(Day(start: current.start, notes: current.notes)) }
                current = (start, [note])
            }
        }
        if let current { days.append(Day(start: current.start, notes: current.notes)) }
        // Equal dates may arrive out of order around a clock change: merge repeats.
        var merged: [Day] = []
        for day in days {
            if let last = merged.last, last.start == day.start {
                merged[merged.count - 1] = Day(start: day.start, notes: last.notes + day.notes)
            } else {
                merged.append(day)
            }
        }
        self.days = merged.sorted { $0.start > $1.start }
    }

    /// The day the list shows for `date`: that day, else the nearest older day
    /// with notes, else the oldest one listed. Nil for an empty list.
    func day(nearest date: Date, calendar: Calendar = .current) -> Day? {
        let target = calendar.startOfDay(for: date)
        return days.first { $0.start <= target } ?? days.last
    }

    /// How many leading (newest) days hold at least `notes` notes: whole days
    /// only, at least one, at most all of them. The list shows only these, so a
    /// redraw never walks the whole library.
    func dayCount(holding notes: Int) -> Int {
        var total = 0
        for (index, day) in days.enumerated() {
            total += day.notes.count
            if total >= notes { return index + 1 }
        }
        return days.count
    }

    /// The number of notes in the first `dayCount` days.
    func noteCount(inFirst dayCount: Int) -> Int {
        days.prefix(dayCount).reduce(0) { $0 + $1.notes.count }
    }

    /// The index of the day that holds note `id`, if listed.
    func dayIndex(of id: UUID) -> Int? {
        days.firstIndex { $0.notes.contains { $0.id == id } }
    }

    /// «Сегодня», «Вчера», else the weekday and date (with the year outside this one).
    static func dayTitle(_ start: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(start, inSameDayAs: now) { return "Сегодня" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(start, inSameDayAs: yesterday) { return "Вчера" }
        var style = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.abbreviated).day().month(.abbreviated)
        if calendar.component(.year, from: start) != calendar.component(.year, from: now) { style = style.year() }
        return start.formatted(style)
    }
}

/// The «Заметки» panel: every note by day, filtered by kind and by the
/// secretary's mark (or citation); «Корзина» lists the library Trash instead.
/// A click opens the note in the note panel (`StudioWindowModel.open`); the
/// selected note is highlighted. `StudioWindowModel.showDay` scrolls it to a day.
struct StudioNoteListView: View {
    let notes: [StudioLibraryNote]
    let revision: UInt64
    let isLoading: Bool
    let document: PersonalDocument?
    let panels: StudioWindowModel
    /// This Mac's sync ledger per note (`StudioCloudSync`); nil while sync is off.
    var cloudStates: NoteCloudStates? = nil

    @AppStorage("WimmStudio.notes.filter") private var filterRaw = StudioNoteList.Filter.all.rawValue
    @AppStorage("WimmStudio.notes.mark") private var markRaw = StudioNoteList.Mark.all.rawValue
    @AppStorage("WimmStudio.notes.trash") private var showsTrash = false
    @State private var trash = StudioTrashNotes()
    /// The marks file's modification date, polled while a mark filter is on:
    /// a secretary pass changes marks without touching any note.
    @State private var marksStamp: Date?
    @State private var list: StudioNoteList?
    @State private var citedNames: Set<String> = []
    /// The list shows the newest days holding about this many notes; «Показать
    /// ещё» and day/note requests grow it. The whole library (~10k rows) in one
    /// `List` made every redraw compare all of it on the main thread.
    @State private var shownNotes = Self.page

    static let page = 300

    private var filter: StudioNoteList.Filter { .init(rawValue: filterRaw) ?? .all }
    private var mark: StudioNoteList.Mark { .init(rawValue: markRaw) ?? .all }
    /// A secretary pass's notes (`StudioWindowModel.showNotes`): shown instead of
    /// the filters and the Trash until dismissed.
    private var selection: StudioWindowModel.NoteSelection? { panels.noteSelection }
    private var source: [StudioLibraryNote] { showsTrash && selection == nil ? trash.notes : notes }
    private var sourceIsLoading: Bool { showsTrash && selection == nil ? trash.isLoading : isLoading }
    private var isNarrowed: Bool { mark != .all || showsTrash }

    private struct BuildKey: Equatable {
        let revision: UInt64
        let count: Int
        let newest: UUID?
        let filter: StudioNoteList.Filter
        let mark: StudioNoteList.Mark
        let trash: Bool
        let marksStamp: Date?
        let citedCount: Int
        let selection: StudioWindowModel.NoteSelection?
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
        .task(id: BuildKey(revision: showsTrash && selection == nil ? trash.revision : revision, count: source.count,
                           newest: source.last?.id, filter: filter, mark: mark, trash: showsTrash,
                           marksStamp: marksStamp, citedCount: citedNames.count, selection: selection)) {
            let notes = source, filter = filter, mark = mark, cited = citedNames
            let only = selection.map { Set($0.lines.keys) }
            let built = await Task.detached(priority: .userInitiated) {
                let marks = only == nil && mark.needsMarks ? AgentMarkStore().marks().mapValues(\.status) : [:]
                return StudioNoteList(notes: notes, filter: filter, mark: mark, marks: marks, cited: cited, only: only)
            }.value
            guard !Task.isCancelled else { return }
            if built != list { list = built }
        }
        // The Trash is read only while it is shown; a library change (a note just
        // trashed) rereads it.
        .task(id: showsTrash && selection == nil ? revision : nil) {
            guard showsTrash, selection == nil else { return }
            await trash.reload()
        }
        .task(id: mark.needsMarks) {
            guard mark.needsMarks else { return }
            while !Task.isCancelled {
                let stamp = Self.marksModified()
                if stamp != marksStamp { marksStamp = stamp }
                try? await Task.sleep(for: .seconds(20))
            }
        }
        // The document's citations are read from the document already loaded: no library walk.
        .task(id: document?.text) {
            citedNames = document.map(StudioTimeline.citedMetadataNames) ?? []
        }
    }

    @ViewBuilder private var header: some View {
        if let selection { selectionHeader(selection) } else { filterHeader }
    }

    /// The named set in place of the filters, with the way back to the library.
    private func selectionHeader(_ selection: StudioWindowModel.NoteSelection) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(Color.accentColor)
            Text(selection.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
            Spacer(minLength: 0)
            if let list {
                Text("\(list.count)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.accentColor)
                    .help(list.count == selection.lines.count ? "Заметки прохода"
                          : "В библиотеке найдено \(list.count) из \(selection.lines.count): остальные удалены или переименованы")
            }
            Button { panels.showNotes(nil) } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Вернуться ко всем заметкам")
                .accessibilityLabel("Вернуться ко всем заметкам")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var filterHeader: some View {
        HStack(spacing: 8) {
            Picker("Вид", selection: Binding(get: { filter }, set: { filterRaw = $0.rawValue })) {
                ForEach(StudioNoteList.Filter.allCases) { option in
                    Label(option.title, systemImage: option.systemImage)
                        .labelStyle(.iconOnly)
                        .help(option.title)
                        .tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            markMenu
            Spacer(minLength: 0)
            if let list {
                Text("\(list.count)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(isNarrowed ? Color.accentColor : .secondary)
                    .help(countHelp(list.count))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    /// Mark and Trash choices; the glyph is filled while either narrows the list.
    private var markMenu: some View {
        Menu {
            Picker("Отметка", selection: Binding(get: { mark }, set: { markRaw = $0.rawValue })) {
                ForEach(StudioNoteList.Mark.allCases) { option in
                    Label(option.title, systemImage: option.systemImage).tag(option)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle(isOn: $showsTrash) { Label("Корзина", systemImage: "trash") }
            if isNarrowed {
                Divider()
                Button("Сбросить") { markRaw = StudioNoteList.Mark.all.rawValue; showsTrash = false }
            }
        } label: {
            Image(systemName: isNarrowed ? "line.3.horizontal.decrease.circle.fill"
                                         : "line.3.horizontal.decrease.circle")
                .foregroundStyle(isNarrowed ? Color.accentColor : .secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(isNarrowed ? narrowingTitle : "Отметка секретаря, документ, корзина")
    }

    private var narrowingTitle: String {
        [showsTrash ? "Корзина" : nil, mark == .all ? nil : mark.title].compactMap { $0 }.joined(separator: " · ")
    }

    private func countHelp(_ count: Int) -> String {
        ([filter.title] + (isNarrowed ? [narrowingTitle] : [])).joined(separator: " · ") + ": \(count)"
    }

    private static func marksModified() -> Date? {
        let url = AgentMarkStore().directory.appendingPathComponent("marks.json")
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    @ViewBuilder
    private var content: some View {
        if let list, !list.days.isEmpty {
            let shown = list.dayCount(holding: shownNotes)
            ScrollViewReader { proxy in
                List(selection: Binding(get: { panels.selectedNoteID }, set: { id in
                    guard let id, let note = list.days.lazy.flatMap(\.notes).first(where: { $0.id == id }) else { return }
                    panels.open(note)
                })) {
                    ForEach(list.days.prefix(shown)) { day in
                        Section {
                            ForEach(day.notes) { note in
                                StudioNoteListRow(note: note, isCited: isCited(note),
                                                  line: selection?.lines[note.fileURL.lastPathComponent],
                                                  cloud: cloudState(of: note))
                                    .tag(note.id)
                            }
                        } header: {
                            dayHeader(day)
                        }
                    }
                    if shown < list.days.count {
                        Button("Показать ещё") { shownNotes = list.noteCount(inFirst: shown) + Self.page }
                            .buttonStyle(.link)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                }
                .listStyle(.sidebar)
                .onChange(of: panels.revealDay) { _, request in
                    guard let request, let day = list.day(nearest: request.day),
                          let first = day.notes.first,
                          let index = list.days.firstIndex(where: { $0.start == day.start }) else { return }
                    reveal(dayIndex: index, in: list) { withAnimation { proxy.scrollTo(first.id, anchor: .top) } }
                }
                .onChange(of: panels.revealNoteID) { _, id in
                    guard let id, let index = list.dayIndex(of: id) else { return }
                    reveal(dayIndex: index, in: list) { proxy.scrollTo(id) }
                }
            }
        } else if list == nil || (sourceIsLoading && source.isEmpty) {
            Spacer()
            ProgressView().controlSize(.small)
            Spacer()
        } else {
            ContentUnavailableView {
                Label(emptyTitle, systemImage: selection != nil ? "tray" : showsTrash ? "trash" : filter.systemImage)
            } description: {
                if selection != nil { Text("Заметок этого прохода в библиотеке нет.") }
                else if isNarrowed { Text(narrowingTitle) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var emptyTitle: String {
        if selection != nil { return "Нет таких заметок" }
        if showsTrash && filter == .all && mark == .all { return "Корзина пуста" }
        return filter == .all && !isNarrowed ? "Заметок нет" : "Нет таких заметок"
    }

    /// Grows the shown days to include `dayIndex`, then scrolls once the rows exist.
    private func reveal(dayIndex: Int, in list: StudioNoteList, scroll: @escaping @MainActor () -> Void) {
        guard dayIndex >= list.dayCount(holding: shownNotes) else { scroll(); return }
        shownNotes = list.noteCount(inFirst: dayIndex + 1)
        DispatchQueue.main.async { scroll() }
    }

    private func dayHeader(_ day: StudioNoteList.Day) -> some View {
        HStack {
            Text(StudioNoteList.dayTitle(day.start))
            Spacer()
            Text("\(day.notes.count)")
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
    }

    /// None in the Trash: its notes are deletes on their way, not uploads.
    private func cloudState(of note: StudioLibraryNote) -> NoteCloudState? {
        guard let cloudStates, !(showsTrash && selection == nil) else { return nil }
        return cloudStates.state(of: note.fileURL)
    }

    private func isCited(_ note: StudioLibraryNote) -> Bool {
        guard !citedNames.isEmpty, let name = note.metadataURL?.lastPathComponent else { return false }
        return citedNames.contains(name)
    }
}

/// One note: kind glyph, the shared label (`StudioNoteLabel`), a mark when the
/// document cites it, whether it reached iCloud, and the time.
struct StudioNoteListRow: View, Equatable {
    let note: StudioLibraryNote
    let isCited: Bool
    /// A line under the label (a pass's reason for the note); nil or empty shows none.
    var line: String?
    /// Nil shows no cloud glyph (sync off, the Trash).
    var cloud: NoteCloudState?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: StudioNoteLabel.icon(note.contentKind))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 12)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(note.studioTitle)
                    .font(.system(size: 12))
                    .lineLimit(2)
                    .truncationMode(.tail)
                if let line, !line.isEmpty {
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .help(line)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isCited {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .help("В документе")
                    .accessibilityLabel("В документе")
            }
            if let cloud { cloudGlyph(cloud) }
            Text(note.absoluteDate.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 1)
        .contextMenu {
            Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([note.fileURL]) }
        }
    }
}

extension StudioNoteListRow {
    /// Quiet when the note is in iCloud; stronger the more it needs a look.
    func cloudGlyph(_ cloud: NoteCloudState) -> some View {
        Image(systemName: cloud.systemImage)
            .font(.system(size: 9))
            .foregroundStyle(cloud.studioStyle)
            .help(cloud.title)
            .accessibilityLabel(cloud.title)
    }
}

extension NoteCloudState {
    var studioStyle: AnyShapeStyle {
        switch self {
        case .inCloud: AnyShapeStyle(.tertiary)
        case .waiting, .notQueued: AnyShapeStyle(.secondary)
        case .failed: AnyShapeStyle(Color.orange)
        }
    }
}

/// The library Trash as list entries, read with the same store as the library
/// (`StudioLibraryStore` over `FileRepository(directory:)`), only while the list
/// shows it. Read-only: nothing here moves or restores a file.
@MainActor @Observable
final class StudioTrashNotes {
    private(set) var notes: [StudioLibraryNote] = []
    private(set) var isLoading = false
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private let store: StudioLibraryStore

    init(directory: URL = FileStore.trashDirectory()) {
        store = StudioLibraryStore(limit: 0, repository: FileRepository(directory: directory), today: { nil })
    }

    func reload() async {
        isLoading = true
        let snapshot = await store.update()
        isLoading = false
        if snapshot.revision != revision || snapshot.entries.count != notes.count {
            notes = snapshot.entries
            revision = snapshot.revision
        }
    }
}

extension StudioLibraryNote {
    /// The note's file sits in the library Trash (a note opened from «Корзина»).
    var isInTrash: Bool {
        fileURL.deletingLastPathComponent().standardizedFileURL.path
            == FileStore.trashDirectory().standardizedFileURL.path
    }
}
