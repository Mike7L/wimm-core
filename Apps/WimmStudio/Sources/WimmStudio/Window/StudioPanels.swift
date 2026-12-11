import Foundation
import Observation
import WimmInfrastructure

/// The panels of Studio's main window, left to right
/// (`docs/Studio_Panels_Plan_2026-11-21.md`). Any of them can be hidden. A note
/// opens inside the «Заметки» list (`StudioNoteListView`); the separate «Заметка»
/// panel is gone (its stored key `note` reads as `notes`).
enum StudioPanel: String, CaseIterable, Identifiable, Sendable {
    case timeline, notes, document, alyona

    var id: String { rawValue }

    var title: String {
        switch self {
        case .timeline: "Таймлайн"
        case .notes: "Заметки"
        case .document: "Документ"
        case .alyona: "Алёна"
        }
    }

    var systemImage: String {
        switch self {
        case .timeline: "calendar.day.timeline.left"
        case .notes: "list.bullet"
        case .document: "doc.text"
        case .alyona: "bubble.left"
        }
    }

    /// ⌘1…⌘4, in window order.
    var shortcut: Character {
        Character(String((StudioPanel.allCases.firstIndex(of: self) ?? 0) + 1))
    }

    /// Nil for a panel that takes the room the fixed ones leave.
    var defaultWidth: CGFloat? {
        switch self {
        case .timeline: 280
        // Wide enough to read the note opened inside the list.
        case .notes: 460
        case .alyona: 340
        case .document: nil
        }
    }

    var minWidth: CGFloat {
        switch self {
        case .timeline: 220
        case .notes: 300
        case .document: 420
        case .alyona: 300
        }
    }

    /// The widest a fixed panel may be dragged; the note list holds a whole note.
    var maxWidth: CGFloat { self == .notes ? 960 : 560 }
}

/// Which panels are shown, how wide the fixed ones are, and the requests that
/// cross panels (open a note, show a document block). Visibility and widths
/// survive relaunches.
@MainActor @Observable
final class StudioWindowModel {
    private(set) var visible: Set<StudioPanel>
    private(set) var widths: [StudioPanel: CGFloat]
    /// The note opened inside the note list: the one link between the panels.
    private(set) var selectedNote: StudioLibraryNote?
    /// A change of note (or hiding the note list) asked for while the note
    /// editor is open; the open note saves the draft first, then applies it.
    private(set) var noteRequest: NoteRequest?
    /// The open note has an editor or a save in flight.
    @ObservationIgnored private(set) var isEditingNote = false
    /// The note the timeline and the note list scroll to; set after a yield so the same id twice still scrolls.
    private(set) var revealNoteID: UUID?
    /// False when the reveal came from a row clicked in the note list: the
    /// timeline still scrolls to it, the list leaves the row where it is.
    @ObservationIgnored private(set) var revealMovesList = true
    /// The day the note list scrolls to (`showDay`); a new request each time,
    /// so the same day twice still scrolls.
    private(set) var revealDay: DayRequest?
    /// A document block to scroll to; the document panel clears it once used.
    var revealBlockID: Int?
    /// A named set of notes the note list narrows to (a secretary pass's
    /// sources); nil shows the library under the list's own filters.
    private(set) var noteSelection: NoteSelection?
    /// Mirror of `PrivateMode.isEnabled`, which is not observable itself.
    private(set) var privateMode: Bool
    /// The Alyona panel is on screen (shown, in a window that is not hidden,
    /// minimized or fully covered). The HUD then leaves her reply to the panel.
    private(set) var alyonaOnScreen = false

    func setAlyonaOnScreen(_ onScreen: Bool) {
        if alyonaOnScreen != onScreen { alyonaOnScreen = onScreen }
    }
    /// The secretary's questions and the unread paragraph changes, one model
    /// for the window: the document panel and the secretary window both read it.
    @ObservationIgnored let inbox = StudioInboxModel()

    @ObservationIgnored private let defaults: UserDefaults

    static let visibleKey = "WimmStudio.panels.visible"
    /// The document window's old timeline switch: read once, when no panel set is stored yet.
    static let legacyTimelineKey = "WimmStudio.showsTimeline"
    /// The removed «Заметка» panel's key in a stored panel set.
    static let legacyNotePanel = "note"
    static func widthKey(_ panel: StudioPanel) -> String { "WimmStudio.panels.width.\(panel.rawValue)" }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.stringArray(forKey: Self.visibleKey) {
            // The old «Заметка» panel shown means notes were read there: they now open in the list.
            visible = Set(stored.compactMap { StudioPanel(rawValue: $0 == Self.legacyNotePanel ? StudioPanel.notes.rawValue : $0) })
        } else {
            var start: Set<StudioPanel> = [.document]
            if defaults.object(forKey: Self.legacyTimelineKey) as? Bool ?? true { start.insert(.timeline) }
            visible = start
        }
        var widths: [StudioPanel: CGFloat] = [:]
        for panel in StudioPanel.allCases where panel.defaultWidth != nil {
            if let value = defaults.object(forKey: Self.widthKey(panel)) as? Double {
                widths[panel] = Self.clamped(CGFloat(value), for: panel)
            }
        }
        self.widths = widths
        privateMode = PrivateMode.isEnabled
    }

    var shownPanels: [StudioPanel] { StudioPanel.allCases.filter(visible.contains) }

    func isVisible(_ panel: StudioPanel) -> Bool { visible.contains(panel) }

    func toggle(_ panel: StudioPanel) { setVisible(panel, !isVisible(panel)) }

    func setVisible(_ panel: StudioPanel, _ shown: Bool) {
        guard shown != isVisible(panel) else { return }
        // The note list never goes away under an open editor: the draft is saved first.
        if panel == .notes, !shown, isEditingNote {
            noteRequest = NoteRequest(action: .hidePanel)
            return
        }
        if shown { visible.insert(panel) } else { visible.remove(panel) }
        defaults.set(StudioPanel.allCases.filter(visible.contains).map(\.rawValue), forKey: Self.visibleKey)
    }

    /// Nil for a flexible panel.
    func width(of panel: StudioPanel) -> CGFloat? {
        guard let fallback = panel.defaultWidth else { return nil }
        return widths[panel] ?? fallback
    }

    /// While dragging: the value changes, nothing is stored yet.
    func setWidth(_ width: CGFloat, for panel: StudioPanel) {
        guard panel.defaultWidth != nil else { return }
        widths[panel] = Self.clamped(width, for: panel)
    }

    func storeWidth(of panel: StudioPanel) {
        guard let width = widths[panel] else { return }
        defaults.set(Double(width), forKey: Self.widthKey(panel))
    }

    static func clamped(_ width: CGFloat, for panel: StudioPanel) -> CGFloat {
        min(max(width, panel.minWidth), max(panel.minWidth, panel.maxWidth))
    }

    var selectedNoteID: UUID? { selectedNote?.id }

    /// Every way of opening a note ends here: it becomes the selected note and
    /// the note list is shown, with the note open in its place. With the editor
    /// open, the switch waits for the note to save the draft (`noteRequest`).
    /// `revealInList`: the list scrolls the note to its top; a row clicked in the
    /// list opens where it is and passes false (the timeline still follows).
    func open(_ note: StudioLibraryNote, revealInList: Bool = true) {
        revealNoteID = nil
        Task { @MainActor in
            await Task.yield()
            revealMovesList = revealInList
            revealNoteID = note.id
        }
        setVisible(.notes, true)
        guard note.id != selectedNote?.id else {
            noteRequest = nil
            selectedNote = note
            return
        }
        if isEditingNote { noteRequest = NoteRequest(action: .select(note)) } else { selectedNote = note }
    }

    /// Folds the open note back into its row (also after it went to the trash).
    func closeNote() {
        if isEditingNote { noteRequest = NoteRequest(action: .select(nil)) } else { selectedNote = nil }
    }

    /// The open note reports its editor; when it closes, a waiting request applies.
    func setEditingNote(_ editing: Bool) {
        isEditingNote = editing
        guard !editing, let request = noteRequest else { return }
        noteRequest = nil
        switch request.action {
        case .select(let note): selectedNote = note
        case .hidePanel: setVisible(.notes, false)
        }
    }

    /// The draft could not be saved, or the user chose to keep editing.
    func dropNoteRequest() { noteRequest = nil }

    /// Shows the document panel and scrolls it to `blockID`.
    func reveal(blockID: Int) {
        setVisible(.document, true)
        revealBlockID = blockID
    }

    /// Shows the note list and scrolls it to `date`'s day (or the nearest
    /// older day with notes under the current filter).
    func showDay(_ date: Date) {
        setVisible(.notes, true)
        revealDay = DayRequest(day: date)
    }

    /// Shows the note list narrowed to `selection`; nil returns it to the library.
    func showNotes(_ selection: NoteSelection?) {
        noteSelection = selection
        if selection != nil { setVisible(.notes, true) }
    }

    func setPrivateMode(_ enabled: Bool) {
        PrivateMode.setStored(enabled)
        privateMode = PrivateMode.isEnabled
    }

    func refreshPrivateMode() { privateMode = PrivateMode.isEnabled }

    struct NoteSelection: Equatable, Sendable {
        let title: String
        /// Note file name → the line shown under the note (why the pass left it out); may be empty.
        let lines: [String: String]
    }

    struct DayRequest: Identifiable, Equatable {
        let id = UUID()
        let day: Date
    }

    struct NoteRequest: Identifiable {
        enum Action {
            /// Nil folds the open note.
            case select(StudioLibraryNote?)
            case hidePanel
        }
        let id = UUID()
        let action: Action
    }
}
