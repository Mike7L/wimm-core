import SwiftUI
import WimmSecretary

/// The numbers of a secretary pass the owner can open, in the order they matter
/// to him. Each one leads to a screen Studio already has: the questions, the
/// document compared with its copy from before the pass, the note list.
enum SecretaryPassPart: String, CaseIterable, Identifiable, Sendable {
    case questions, changed, added, leftOut, unfinished, returned

    var id: String { rawValue }

    var title: String {
        switch self {
        case .questions: "вопросы"
        case .changed: "изменено"
        case .added: "добавлено"
        case .leftOut: "не вошло"
        case .unfinished: "не доделано"
        case .returned: "снова в очереди"
        }
    }

    var help: String {
        switch self {
        case .questions: "Новые вопросы секретаря к тебе"
        case .changed: "Правки, которые заменили или убрали прежний текст, и переписанные строки состояния"
        case .added: "Правки, которые только добавили текст"
        case .leftOut: "Заметки, из которых секретарь ничего не внёс, с его причиной"
        case .unfinished: "Заметки с пустой или оборванной расшифровкой: ждут нового текста"
        case .returned: "Заметки, которые секретарь не упомянул или чьи правки отклонены: придут в следующий проход"
        }
    }

    func count(in digest: SecretaryPassDigest) -> Int {
        switch self {
        case .questions: digest.questions.count
        case .changed: digest.changed
        case .added: digest.added
        case .leftOut: digest.leftOut.count
        case .unfinished: digest.unfinished.count
        case .returned: digest.returned.count
        }
    }

    /// The notes behind the number; nil for the parts that are document text or questions.
    func sources(in digest: SecretaryPassDigest) -> [SecretaryPassDigest.Source]? {
        switch self {
        case .leftOut: digest.leftOut
        case .unfinished: digest.unfinished
        case .returned: digest.returned
        case .questions, .changed, .added: nil
        }
    }

    /// Every part but «снова в очереди», which is shown only when something came back.
    static func shown(for digest: SecretaryPassDigest) -> [SecretaryPassPart] {
        allCases.filter { $0 != .returned || !digest.returned.isEmpty }
    }
}

/// The words around the numbers. Labels come before numbers («вопросы 3»), so no plural forms.
enum SecretaryPassText {
    private static let locale = Locale(identifier: "ru_RU")

    /// «Проход 21 нояб., 23:12»: the run's start.
    static func title(_ run: SecretaryRunSummary) -> String {
        guard let start = run.startedAt else { return "Проход" }
        return "Проход " + start.formatted(Date.FormatStyle(locale: locale).day().month(.abbreviated).hour().minute())
    }

    /// «заметок 31 · 20 нояб. – 21 нояб.»: how many notes the packet held and when they were made.
    static func notes(_ digest: SecretaryPassDigest, now: Date = Date(), calendar: Calendar = .current) -> String {
        (["заметок \(digest.sourceCount)"] + (digest.noteDates.map { [range($0, now: now, calendar: calendar)] } ?? []))
            .joined(separator: " · ")
    }

    static func range(_ dates: ClosedRange<Date>, now: Date = Date(), calendar: Calendar = .current) -> String {
        func day(_ date: Date) -> String {
            var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).day().month(.abbreviated)
            if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
            return date.formatted(style)
        }
        let first = day(dates.lowerBound), last = day(dates.upperBound)
        return first == last ? first : "\(first) – \(last)"
    }

    /// The non-zero parts on one line, for a history row.
    static func brief(_ digest: SecretaryPassDigest) -> String {
        guard digest.accepted else { return "ответ отклонён" }
        let parts = SecretaryPassPart.shown(for: digest).compactMap { part -> String? in
            let count = part.count(in: digest)
            return count == 0 ? nil : "\(part.title) \(count)"
        }
        return parts.isEmpty ? "ничего не записано" : parts.joined(separator: " · ")
    }

    /// The note list's view of one part: its notes, each with the secretary's reason.
    static func selection(_ part: SecretaryPassPart, of run: SecretaryRunSummary, digest: SecretaryPassDigest) -> StudioWindowModel.NoteSelection? {
        guard let sources = part.sources(in: digest), !sources.isEmpty else { return nil }
        let lines = Dictionary(sources.map { (URL(fileURLWithPath: $0.file).lastPathComponent, $0.reason ?? "") },
                               uniquingKeysWith: { first, _ in first })
        return .init(title: "\(title(run)) · \(part.title)", lines: lines)
    }
}

/// A pass as numbers: tiles in the secretary window, one line above the document.
/// A part with nothing in it is shown but cannot be opened.
struct SecretaryPassStrip: View {
    enum Style { case tiles, line }

    let digest: SecretaryPassDigest
    var style: Style = .tiles
    var selected: SecretaryPassPart?
    let onPick: (SecretaryPassPart) -> Void

    var body: some View {
        switch style {
        case .tiles:
            HStack(spacing: 8) {
                ForEach(SecretaryPassPart.shown(for: digest)) { part in tile(part) }
            }
        case .line:
            let parts = SecretaryPassPart.shown(for: digest).filter { $0.count(in: digest) > 0 }
            HStack(spacing: 10) {
                if parts.isEmpty {
                    Text("ничего не записано").foregroundStyle(.secondary)
                }
                ForEach(parts) { part in
                    Button { onPick(part) } label: {
                        (Text(part.title).foregroundStyle(.secondary) + Text(" \(part.count(in: digest))").fontWeight(.semibold))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help(part.help)
                }
            }
            .font(.system(size: 12))
            .monospacedDigit()
        }
    }

    private func tile(_ part: SecretaryPassPart) -> some View {
        let count = part.count(in: digest)
        let isSelected = selected == part
        return Button { onPick(part) } label: {
            VStack(spacing: 2) {
                Text("\(count)").font(.title2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(count == 0 ? .tertiary : .primary)
                Text(part.title).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(isSelected ? Color.accentColor.opacity(0.6) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(count == 0)
        .help(part.help)
        .accessibilityLabel("\(part.title): \(count)")
    }
}
