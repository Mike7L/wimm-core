import AppKit
import SwiftUI
import WimmDomain
import WimmInfrastructure
import WimmDocumentUI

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
            case .unmarked: return marks[note.fileName] == nil
            case .cited: return note.metadataName.map(cited.contains) ?? false
            case .pending, .applied, .noise, .failed:
                return marks[note.fileName] == status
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
    /// Every listed note's id.
    let ids: Set<UUID>
    /// The open note was not under the filters (or not in the shown source) and
    /// is listed anyway, in its day, so it can open in its row.
    let addedOpenNote: UUID?
    var count: Int { days.reduce(0) { $0 + $1.notes.count } - (addedOpenNote == nil ? 0 : 1) }

    /// `notes` in `RecentNotes.allNotes` order (oldest first). `only` (note
    /// file names) replaces the kind and mark filters: a named set is shown whole.
    /// `open`, the note open in the list, is always listed: a note opened from the
    /// timeline, the document or the HUD shows even when the filters leave it out.
    init(notes: [StudioLibraryNote], filter: Filter, mark: Mark = .all,
         marks: [String: AgentMarkStore.Mark.Status] = [:], cited: Set<String> = [],
         only: Set<String>? = nil, open: StudioLibraryNote? = nil, calendar: Calendar = .current) {
        var days: [Day] = []
        var current: (start: Date, notes: [StudioLibraryNote])?
        var listed = Set<UUID>()
        var shown = notes.reversed().filter { note in
            only.map { $0.contains(note.fileName) }
                ?? (filter.includes(note) && mark.includes(note, marks: marks, cited: cited))
        }
        var added: UUID?
        if let open, !shown.contains(where: { $0.id == open.id }) {
            // Newest first, as `shown` is: before the first older note.
            let index = shown.firstIndex { $0.absoluteDate < open.absoluteDate } ?? shown.endIndex
            shown.insert(open, at: index)
            added = open.id
        }
        for note in shown {
            listed.insert(note.id)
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
        ids = listed
        addedOpenNote = added
    }

    /// The listed notes in list order (newest first), through the first `dayCount` days.
    func notes(inFirst dayCount: Int) -> [StudioLibraryNote] {
        days.prefix(dayCount).flatMap(\.notes)
    }

    /// The note `offset` rows away from `id` in the first `dayCount` days; nil past either end.
    func neighbor(of id: UUID, offset: Int, inFirst dayCount: Int) -> StudioLibraryNote? {
        let order = notes(inFirst: dayCount)
        guard let index = order.firstIndex(where: { $0.id == id }) else { return nil }
        let target = index + offset
        return order.indices.contains(target) ? order[target] : nil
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

    /// `dayCount(holding:)`, grown to keep the day of note `id` (the open note): a
    /// rebuild never drops the note being read or edited out of the shown days.
    func dayCount(holding notes: Int, keeping id: UUID?) -> Int {
        let open = id.flatMap(dayIndex(of:)).map { $0 + 1 } ?? 0
        return max(dayCount(holding: notes), open)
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
/// A click opens the note in its own row (`StudioWindowModel.open`): the row
/// becomes the whole note (`noteView`), whose one head line also folds it and
/// opens its neighbours (`StudioOpenNoteControls`). One note is open at a time; ↑/↓ open the
/// neighbours, Esc folds it. `StudioWindowModel.showDay` scrolls to a day.
struct StudioNoteListView<NoteView: View>: View {
    let notes: [StudioLibraryNote]
    let revision: UInt64
    let isLoading: Bool
    let document: PersonalDocument?
    let panels: StudioWindowModel
    /// This Mac's sync ledger per note (`StudioCloudSync`); nil while sync is off.
    var cloudStates: NoteCloudStates? = nil
    /// Why `notes` may be old or missing.
    var errorMessage: String? = nil
    /// The open note's whole view (`StudioNotePanel` in embedded mode), with the
    /// list's fold and neighbours for its head line.
    @ViewBuilder let noteView: (StudioLibraryNote, StudioOpenNoteControls) -> NoteView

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
    /// A note asked to be shown before the list held it (an open note the filters
    /// left out is added by the next build): scrolled to once it is listed.
    @State private var pendingReveal: UUID?
    @State private var scrollFinder = StudioListScrollFinder()
    @FocusState private var listFocused: Bool

    static var page: Int { 300 }

    private var filter: StudioNoteList.Filter { .init(rawValue: filterRaw) ?? .all }
    private var mark: StudioNoteList.Mark { .init(rawValue: markRaw) ?? .all }
    /// A secretary pass's notes (`StudioWindowModel.showNotes`): shown instead of
    /// the filters and the Trash until dismissed.
    private var selection: StudioWindowModel.NoteSelection? { panels.noteSelection }
    private var source: [StudioLibraryNote] { showsTrash && selection == nil ? trash.notes : notes }
    private var sourceIsLoading: Bool { showsTrash && selection == nil ? trash.isLoading : isLoading }
    private var sourceError: String? { showsTrash && selection == nil ? trash.errorMessage : errorMessage }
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
        /// The open note while the filters leave it out (it is added to the list); nil otherwise.
        let addedOpen: UUID?
    }

    /// The open note when the list must add it: not listed yet, or listed only because it is open.
    private var addedOpenID: UUID? {
        guard let open = panels.selectedNote else { return nil }
        guard let list else { return open.id }
        return !list.ids.contains(open.id) || list.addedOpenNote == open.id ? open.id : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let sourceError {
                Label(sourceError, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11)).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 6)
            }
            content
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: BuildKey(revision: showsTrash && selection == nil ? trash.revision : revision, count: source.count,
                           newest: source.last?.id, filter: filter, mark: mark, trash: showsTrash,
                           marksStamp: marksStamp, citedCount: citedNames.count, selection: selection,
                           addedOpen: addedOpenID)) {
            let notes = source, filter = filter, mark = mark, cited = citedNames
            let only = selection.map { Set($0.lines.keys) }
            let open = panels.selectedNote
            let built = await Task.detached(priority: .userInitiated) {
                let marks = only == nil && mark.needsMarks ? AgentMarkStore().marksForDisplay().mapValues(\.status) : [:]
                return StudioNoteList(notes: notes, filter: filter, mark: mark, marks: marks, cited: cited,
                                      only: only, open: open)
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
            let shown = list.dayCount(holding: shownNotes, keeping: panels.selectedNoteID)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(list.days.prefix(shown)) { day in
                            daySections(day, list: list, shown: shown)
                        }
                        if shown < list.days.count {
                            Button("Показать ещё") { shownNotes = list.noteCount(inFirst: shown) + Self.page }
                                .buttonStyle(.link)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 10)
                    .background(StudioListScrollProbe(finder: scrollFinder))
                }
                // The list takes the arrows and Esc once a row was clicked; a text
                // being edited or selected inside the open note keeps its own keys.
                .focusable()
                .focused($listFocused)
                .focusEffectDisabled()
                .onKeyPress(.downArrow) { step(1, in: list, shown: shown) }
                .onKeyPress(.upArrow) { step(-1, in: list, shown: shown) }
                .onKeyPress(.escape) {
                    guard panels.selectedNoteID != nil else { return .ignored }
                    panels.closeNote()
                    return .handled
                }
                .onChange(of: panels.revealDay, initial: true) { _, request in
                    guard let request, let day = list.day(nearest: request.day),
                          let first = day.notes.first,
                          let index = list.days.firstIndex(where: { $0.start == day.start }) else { return }
                    reveal(dayIndex: index, in: list) { withAnimation { proxy.scrollTo(first.id, anchor: .top) } }
                }
                // `initial`: a note opened while the list was hidden or loading is shown
                // once the list appears. While the open note's editor still saves its
                // draft (`noteRequest`), the list does not scroll it away: the reveal
                // waits for the new note to be selected.
                .onChange(of: panels.revealNoteID, initial: true) { _, id in
                    guard let id, panels.revealMovesList else { return }
                    guard panels.noteRequest == nil, let index = list.dayIndex(of: id) else { pendingReveal = id; return }
                    pendingReveal = nil
                    reveal(dayIndex: index, in: list) { DispatchQueue.main.async { scrollToNote(id, proxy: proxy) } }
                }
                .onChange(of: list) { _, list in
                    guard panels.noteRequest == nil, let id = pendingReveal, let index = list.dayIndex(of: id) else { return }
                    pendingReveal = nil
                    reveal(dayIndex: index, in: list) { scrollToNote(id, proxy: proxy) }
                }
                .onChange(of: panels.selectedNoteID) { old, new in
                    if let id = pendingReveal, panels.noteRequest == nil {
                        if new == id, let index = list.dayIndex(of: id) {
                            pendingReveal = nil
                            reveal(dayIndex: index, in: list) { DispatchQueue.main.async { scrollToNote(id, proxy: proxy) } }
                            return
                        }
                        // Not listed yet: the next build adds it (`onChange(of: list)`). Another note: dropped.
                        if new != id { pendingReveal = nil }
                    }
                    // A folded note keeps its place: its row comes back where the note was.
                    guard new == nil, let old, list.ids.contains(old) else { return }
                    DispatchQueue.main.async { proxy.scrollTo(old) }
                }
            }
        } else if list == nil || (sourceIsLoading && source.isEmpty) {
            Spacer()
            ProgressView().controlSize(.small)
            Spacer()
        } else if sourceError != nil, source.isEmpty {
            // Not «Заметок нет»: nobody knows that.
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

    /// One day: its rows under a header that stays on top. The open note takes its
    /// row's place; the day keeps one section, so opening a note never rebuilds the
    /// lazy stack's sections (a rebuild left stale rows on screen).
    private func daySections(_ day: StudioNoteList.Day, list: StudioNoteList, shown: Int) -> some View {
        Section {
            ForEach(day.notes) { note in
                // The open note grows from its row: same place, same columns, the
                // row's hover tint kept as its fill. No margin, so nothing above or
                // beside the row moves.
                Group {
                    if note.id == panels.selectedNoteID {
                        noteView(note, controls(for: note, list: list, shown: shown))
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                    } else {
                        row(note, list: list, shown: shown)
                    }
                }
                .id(note.id)
            }
        } header: {
            dayHeader(day)
        }
    }

    private func row(_ note: StudioLibraryNote, list: StudioNoteList, shown: Int) -> some View {
        StudioNoteListRowButton(note: note, isCited: isCited(note),
                                line: selection?.lines[note.fileURL.lastPathComponent],
                                cloud: cloudState(of: note)) {
            listFocused = true
            panels.open(note, revealInList: opensAbove(note, list: list, shown: shown))
        }
    }

    /// A clicked row opens where it is. Only when the note open now is above it does
    /// the list scroll: that note folds, and the clicked one would slide up out of place.
    private func opensAbove(_ note: StudioLibraryNote, list: StudioNoteList, shown: Int) -> Bool {
        guard let open = panels.selectedNoteID, open != note.id else { return false }
        let notes = list.notes(inFirst: shown)
        guard let openIndex = notes.firstIndex(where: { $0.id == open }),
              let index = notes.firstIndex(where: { $0.id == note.id }) else { return false }
        return openIndex < index
    }

    /// The pinned day header's height, kept free above a revealed open note.
    static var dayHeaderHeight: CGFloat { 42 }

    /// Scrolls a note to the top. An open note then moves down by one day header:
    /// `scrollTo` ignores the pinned header, which would cover the note's head line,
    /// and in a lazy stack it only reaches whole rows, so the list's own scroll view
    /// takes the last step.
    private func scrollToNote(_ id: UUID, proxy: ScrollViewProxy) {
        proxy.scrollTo(id, anchor: .top)
        guard id == panels.selectedNoteID else { return }
        // SwiftUI applies `scrollTo` with its next update, after the main queue's
        // next turn: the step waits for it.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { [scrollFinder] in
            scrollFinder.uncover(Self.dayHeaderHeight)
        }
    }

    /// What the open note's head line needs from the list.
    private func controls(for note: StudioLibraryNote, list: StudioNoteList, shown: Int) -> StudioOpenNoteControls {
        let open = { (target: StudioLibraryNote) -> () -> Void in { listFocused = true; panels.open(target) } }
        return StudioOpenNoteControls(outsideFilter: list.addedOpenNote == note.id,
                                      cloud: cloudState(of: note),
                                      fold: { panels.closeNote() },
                                      previous: list.neighbor(of: note.id, offset: -1, inFirst: shown).map(open),
                                      next: list.neighbor(of: note.id, offset: 1, inFirst: shown).map(open))
    }

    /// ↑/↓: the neighbouring note opens; with none open, the first one does.
    private func step(_ offset: Int, in list: StudioNoteList, shown: Int) -> KeyPress.Result {
        let target = panels.selectedNoteID.map { list.neighbor(of: $0, offset: offset, inFirst: shown) }
            ?? list.notes(inFirst: shown).first
        guard let target else { return .ignored }
        panels.open(target)
        return .handled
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
        HStack(alignment: .firstTextBaseline) {
            Text(StudioNoteList.dayTitle(day.start))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(day.notes.count)")
                .font(.system(size: 11, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .padding(.leading, 12).padding(.trailing, 12)
        .padding(.top, 20)
        .padding(.bottom, 6)
        .frame(height: Self.dayHeaderHeight, alignment: .bottom)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// None in the Trash: its notes are deletes on their way, not uploads.
    private func cloudState(of note: StudioLibraryNote) -> NoteCloudState? {
        guard let cloudStates, !(showsTrash && selection == nil) else { return nil }
        return cloudStates.state(of: note.fileURL)
    }

    private func isCited(_ note: StudioLibraryNote) -> Bool {
        guard !citedNames.isEmpty, let name = note.metadataName else { return false }
        return citedNames.contains(name)
    }
}

/// The list's part of the open note's head line: fold it, open a neighbour, and
/// whether the list's filters hide it (it was opened from elsewhere).
struct StudioOpenNoteControls {
    var outsideFilter = false
    /// Whether the note reached iCloud (`NoteCloudState`); nil while sync is off.
    var cloud: NoteCloudState? = nil
    var fold: () -> Void = {}
    var previous: (() -> Void)? = nil
    var next: (() -> Void)? = nil
}

/// A folded note: its row as a button that opens it, tinted under the pointer.
struct StudioNoteListRowButton: View {
    let note: StudioLibraryNote
    let isCited: Bool
    var line: String?
    var cloud: NoteCloudState?
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            StudioNoteListRow(note: note, isCited: isCited, line: line, cloud: cloud, hovering: hovering)
                .contentShape(Rectangle())
                .background(hovering ? Color.primary.opacity(0.045) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityHint("Открыть заметку")
    }
}

/// The list's three columns, shared by a folded row and the open note
/// (`StudioNotePanel` embedded), so opening a note leaves its glyph, its first
/// lines and its time where they were.
enum StudioNoteListLayout {
    static let leading: CGFloat = 8
    static let trailing: CGFloat = 12
    static let top: CGFloat = 8
    static let bottom: CGFloat = 9
    /// The kind glyph, and in the open note fold, device and cloud below it.
    static let glyphColumn: CGFloat = 22
    /// The time, and in the open note the note's actions below it.
    static let gutter: CGFloat = 52
    static let spacing: CGFloat = 6
    /// The preview and the open text: one size and line spacing, so the text
    /// continues its own preview (`MarkdownTextView` at `textScale`).
    static let textSize: CGFloat = 13
    static var textScale: CGFloat { textSize / MarkdownTextView.bodyFontSize }
    static var lineSpacing: CGFloat { 6 * textScale }
    /// The preview's and the open text's colour: one, so opening does not darken the line.
    static let textColor = Color.primary.opacity(0.86)

    static func time(_ date: Date) -> some View {
        Text(date.formatted(date: .omitted, time: .shortened))
            .font(.system(size: 11, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
            .help(date.formatted(date: .long, time: .shortened))
    }

    static func kindGlyph(_ kind: NoteContent.Kind) -> some View {
        Image(systemName: StudioNoteLabel.icon(kind))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(height: 18)
            .accessibilityHidden(true)
    }
}

/// One folded note in three columns: the kind glyph (an unfold arrow below it
/// under the pointer), two lines of the shared label (`StudioNoteLabel`, a
/// heading part bold), and the time with a mark when the document cites it and
/// a cloud only while the note has not reached iCloud.
struct StudioNoteListRow: View, Equatable {
    let note: StudioLibraryNote
    let isCited: Bool
    /// A line under the label (a pass's reason for the note); nil or empty shows none.
    var line: String?
    /// Nil shows no cloud glyph (sync off, the Trash).
    var cloud: NoteCloudState?
    var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: StudioNoteListLayout.spacing) {
            // The unfold arrow hangs below the glyph without taking height: a
            // one-line row stays one line tall.
            StudioNoteListLayout.kindGlyph(note.contentKind)
                .frame(width: StudioNoteListLayout.glyphColumn)
                .overlay(alignment: .top) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .offset(y: 20)
                        .opacity(hovering ? 1 : 0)
                        .accessibilityHidden(true)
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(StudioNoteLabel.listPreview(note.studioTitle, headLength: note.headLength))
                    .font(.system(size: StudioNoteListLayout.textSize))
                    .lineSpacing(StudioNoteListLayout.lineSpacing)
                    .foregroundStyle(StudioNoteListLayout.textColor)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                if let line, !line.isEmpty {
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .help(line)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 5) {
                StudioNoteListLayout.time(note.absoluteDate)
                HStack(spacing: 5) {
                    if isCited {
                        Image(systemName: "doc.text")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .help("В документе")
                            .accessibilityLabel("В документе")
                    }
                    if let cloud, cloud != .inCloud { cloudGlyph(cloud) }
                }
            }
            .padding(.top, 2)
            .frame(width: StudioNoteListLayout.gutter, alignment: .trailing)
        }
        .padding(.leading, StudioNoteListLayout.leading).padding(.trailing, StudioNoteListLayout.trailing)
        .padding(.top, StudioNoteListLayout.top).padding(.bottom, StudioNoteListLayout.bottom)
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

/// The library Trash as list entries, read only while the list shows it.
@MainActor @Observable
final class StudioTrashNotes {
    private(set) var notes: [StudioLibraryNote] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private let list = StudioLibraryList(folder: .trash)
    @ObservationIgnored private var task: Task<Void, Never>?

    /// One reading after another: the view that asks is restarted while the last one still runs.
    func reload() async {
        let previous = task
        let task = Task { await previous?.value; await read() }
        self.task = task
        await task.value
    }

    private func read() async {
        isLoading = true
        defer { isLoading = false }
        do {
            var unread = try await list.look(.all).left
            while unread > 0 { unread = try await list.look(.step).left }
            errorMessage = nil
            guard await list.news > 0 else { return }
            notes = await list.notes().all
            revision &+= 1
        } catch {
            log("[Notes] trash failed: \((error as? NoteReadError)?.code ?? "unreadable answer")")
            errorMessage = error.localizedDescription
        }
    }
}

extension StudioLibraryNote {
    /// The note's file sits in the library Trash (a note opened from «Корзина»).
    var isInTrash: Bool { folder == StudioNotePath.folder(.trash) }
}

/// The note list's AppKit scroll view, for the one step `scrollTo` cannot take.
@MainActor
final class StudioListScrollFinder {
    weak var scrollView: NSScrollView?

    /// Moves the content down by `height` (toward its start), never past the start.
    func uncover(_ height: CGFloat) {
        guard let scrollView, let document = scrollView.documentView else {
            log("[Notes] uncover: no scroll view")
            return
        }
        let clip = scrollView.contentView
        var origin = clip.bounds.origin
        if document.isFlipped {
            guard origin.y > 0 else { return }
            origin.y = max(0, origin.y - height)
        } else {
            let top = max(0, document.frame.height - clip.bounds.height)
            guard origin.y < top else { return }
            origin.y = min(top, origin.y + height)
        }
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }
}

/// Finds the scroll view around the list's content.
private struct StudioListScrollProbe: NSViewRepresentable {
    let finder: StudioListScrollFinder

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.finder = finder
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.finder = finder
        finder.scrollView = view.enclosingScrollView ?? finder.scrollView
    }

    final class Probe: NSView {
        weak var finder: StudioListScrollFinder?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let scrollView = enclosingScrollView { finder?.scrollView = scrollView }
        }
    }
}
