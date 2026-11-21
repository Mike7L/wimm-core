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

    /// `notes` in `RecentNotes.allNotes` order (oldest first).
    init(notes: [StudioLibraryNote], filter: Filter, calendar: Calendar = .current) {
        var days: [Day] = []
        var current: (start: Date, notes: [StudioLibraryNote])?
        for note in notes.reversed() where filter.includes(note) {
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

/// The «Заметки» panel: every note by day, filtered by kind. A click opens the
/// note in the note panel (`StudioWindowModel.open`); the selected note is
/// highlighted. `StudioWindowModel.showDay` scrolls it to a day.
struct StudioNoteListView: View {
    let notes: [StudioLibraryNote]
    let revision: UInt64
    let isLoading: Bool
    let document: PersonalDocument?
    let panels: StudioWindowModel

    @AppStorage("WimmStudio.notes.filter") private var filterRaw = StudioNoteList.Filter.all.rawValue
    @State private var list: StudioNoteList?
    @State private var citedNames: Set<String> = []
    /// The list shows the newest days holding about this many notes; «Показать
    /// ещё» and day/note requests grow it. The whole library (~10k rows) in one
    /// `List` made every redraw compare all of it on the main thread.
    @State private var shownNotes = Self.page

    static let page = 300

    private var filter: StudioNoteList.Filter { .init(rawValue: filterRaw) ?? .all }

    private struct BuildKey: Equatable {
        let revision: UInt64
        let count: Int
        let newest: UUID?
        let filter: StudioNoteList.Filter
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
        .task(id: BuildKey(revision: revision, count: notes.count, newest: notes.last?.id, filter: filter)) {
            let notes = notes, filter = filter
            let built = await Task.detached(priority: .userInitiated) {
                StudioNoteList(notes: notes, filter: filter)
            }.value
            guard !Task.isCancelled else { return }
            if built != list { list = built }
        }
        // The document's citations are read from the document already loaded: no library walk.
        .task(id: document?.text) {
            citedNames = document.map(StudioTimeline.citedMetadataNames) ?? []
        }
    }

    private var header: some View {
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
            Spacer(minLength: 0)
            if let list {
                Text("\(list.count)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help("\(filter.title): \(list.count)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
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
                                StudioNoteListRow(note: note, isCited: isCited(note))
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
        } else if list == nil || (isLoading && notes.isEmpty) {
            Spacer()
            ProgressView().controlSize(.small)
            Spacer()
        } else {
            ContentUnavailableView {
                Label(filter == .all ? "Заметок нет" : "Нет заметок этого вида",
                      systemImage: filter.systemImage)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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

    private func isCited(_ note: StudioLibraryNote) -> Bool {
        guard !citedNames.isEmpty, let name = note.metadataURL?.lastPathComponent else { return false }
        return citedNames.contains(name)
    }
}

/// One note: kind glyph, the shared label (`StudioNoteLabel`), the time, and a
/// mark when the document cites it.
struct StudioNoteListRow: View, Equatable {
    let note: StudioLibraryNote
    let isCited: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: StudioNoteLabel.icon(note.contentKind))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 12)
                .accessibilityHidden(true)
            Text(note.studioTitle)
                .font(.system(size: 12))
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isCited {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .help("В документе")
                    .accessibilityLabel("В документе")
            }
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
