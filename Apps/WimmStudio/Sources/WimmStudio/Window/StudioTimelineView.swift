import AppKit
import SwiftUI
import WimmDomain
import WimmInfrastructure

/// The «Таймлайн» panel: a column of days (or weeks, months, years — the zoom),
/// newest first. Each row's bar is the period's notes in time order, colored by
/// kind, its length how many notes there are (`StudioTimeline.barWidth`). The
/// whole bar is the target: the pointer picks the note under it, however thin
/// its slot, and the row's title line names it; a click opens it
/// (`StudioWindowModel.open`). A click on the title line scrolls the note list
/// to that period (`StudioWindowModel.showDay`).
struct StudioTimelineView: View {
    let notes: [StudioLibraryNote]
    let revision: UInt64
    /// The library is still being read: no notes yet does not mean there are none.
    let isLoading: Bool
    var errorMessage: String?
    let document: PersonalDocument?
    let panels: StudioWindowModel

    @AppStorage("WimmStudio.timelineZoom") private var zoomRaw = StudioTimeline.Zoom.day.rawValue
    @AppStorage("WimmStudio.timelineCitedOnly") private var citedOnly = false
    @State private var timeline: StudioTimeline?
    @State private var openGroupID: String?
    @State private var hoveredKey: String?
    @State private var hoveredNoteID: UUID?
    /// Parsed once per document text, not on every redraw.
    @State private var citedNames: Set<String> = []

    private var zoom: StudioTimeline.Zoom { .init(rawValue: zoomRaw) ?? .day }

    private struct TaskKey: Equatable {
        let revision: UInt64
        let count: Int
        let newest: UUID?
        let zoom: StudioTimeline.Zoom
        let cited: Set<String>
        let citedOnly: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let timeline, !timeline.buckets.isEmpty {
                column(timeline)
            } else if timeline == nil || isLoading || timeline?.totalCount != notes.count {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            } else {
                Spacer()
                Text(emptyText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                Spacer()
            }
            Divider()
            legend
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
        .task(id: document?.text) {
            citedNames = document.map(StudioTimeline.citedMetadataNames) ?? []
        }
        .task(id: TaskKey(revision: revision, count: notes.count, newest: notes.last?.id, zoom: zoom, cited: citedNames, citedOnly: citedOnly)) {
            let notes = notes, zoom = zoom, cited = citedNames, citedOnly = citedOnly
            let built = await Task.detached(priority: .userInitiated) {
                StudioTimeline(notes: notes, zoom: zoom, citedMetadataNames: cited, citedOnly: citedOnly)
            }.value
            // A newer list has its own task: an older one that ends later must not replace it.
            if !Task.isCancelled { timeline = built }
        }
    }

    private var emptyText: String {
        if notes.isEmpty { return errorMessage ?? "Заметок пока нет" }
        return "В документе нет ссылок на заметки"
    }

    private func column(_ timeline: StudioTimeline) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1, pinnedViews: [.sectionHeaders]) {
                    ForEach(sectionRuns(timeline.buckets), id: \.start) { run in
                        Section {
                            ForEach(run.buckets) { bucket in
                                bucketRow(bucket, longest: timeline.longestBucketCount)
                            }
                        } header: {
                            if let start = run.start {
                                sectionHeader(start)
                            }
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
                .padding(.top, zoom.sectionComponent == nil ? 8 : 0)
            }
            .onChange(of: panels.revealNoteID) { _, id in
                guard let id, let bucket = timeline.buckets.first(where: { $0.segments.contains { $0.id == id } }) else { return }
                withAnimation { proxy.scrollTo(bucket.id, anchor: .center) }
            }
        }
    }

    private var header: some View {
        Picker("Масштаб", selection: $zoomRaw) {
            ForEach(StudioTimeline.Zoom.allCases, id: \.rawValue) { z in
                Text(z.label).tag(z.rawValue)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ForEach(StudioTimeline.Kind.allCases, id: \.self) { kind in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2).fill(color(for: kind)).frame(width: 8, height: 8)
                        Text(kind.title)
                    }
                }
            }
            Text("Длина — сколько заметок; наведите, чтобы увидеть заметку")
            HStack {
                Toggle("Только в документе", isOn: $citedOnly)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Spacer()
                if let timeline {
                    Text("\(timeline.citedCount)/\(timeline.totalCount)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .help("В документе: \(timeline.citedCount) из \(timeline.totalCount)")
                }
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private struct SectionRun {
        let start: Date?
        let buckets: [StudioTimeline.Bucket]
    }

    private func sectionRuns(_ buckets: [StudioTimeline.Bucket]) -> [SectionRun] {
        var runs: [SectionRun] = []
        for bucket in buckets {
            if let last = runs.last, last.start == bucket.section {
                runs[runs.count - 1] = SectionRun(start: last.start, buckets: last.buckets + [bucket])
            } else {
                runs.append(SectionRun(start: bucket.section, buckets: [bucket]))
            }
        }
        return runs
    }

    private func sectionHeader(_ start: Date) -> some View {
        let style: Date.FormatStyle = zoom == .month ? .dateTime.year() : .dateTime.month(.wide).year()
        return Text(start.formatted(style).uppercased())
            .font(.system(size: 10.5, weight: .bold))
            .kerning(0.6)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.95))
    }

    private func bucketRow(_ bucket: StudioTimeline.Bucket, longest: Int) -> some View {
        let selected = panels.selectedNoteID.map { id in bucket.segments.contains { $0.id == id } } ?? false
        let rowKey = "row-\(bucket.id.timeIntervalSince1970)"
        let pointed = hoveredNoteID.flatMap { id in bucket.segments.first { $0.id == id } }
        return VStack(alignment: .leading, spacing: 5) {
            Button { panels.show(bucket) } label: {
                HStack(alignment: .firstTextBaseline) {
                    if let pointed {
                        // The note under the pointer takes the title line.
                        Text(pointed.note.absoluteDate.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(pointed.note.studioTitle)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    } else {
                        Text(bucketLabel(bucket.start))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text("\(bucket.segments.count) · \(StudioTimeline.durationLabel(bucket.minutes))")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(rowHelp(bucket))
            .accessibilityLabel("\(bucketLabel(bucket.start)), \(StudioTimeline.durationLabel(bucket.minutes))")
            .accessibilityHint("Показать в списке заметок")

            bar(bucket, longest: longest)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? Color.accentColor.opacity(0.14)
                      : hoveredKey == rowKey ? Color.primary.opacity(0.05) : .clear)
        )
        .onHover { trackHover(rowKey, $0) }
        .id(bucket.id)
    }

    private func bar(_ bucket: StudioTimeline.Bucket, longest: Int) -> some View {
        GeometryReader { geo in
            let width = StudioTimeline.barWidth(count: bucket.segments.count, longest: longest, available: geo.size.width)
            if zoom.showsIndividualNotes {
                noteStrip(bucket, width: width)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            } else {
                // A month or a year holds thousands of notes: one bar per kind,
                // each as long as its share of the notes, with a note picker.
                let total = Double(max(1, bucket.segments.count))
                HStack(spacing: 1) {
                    ForEach(bucket.groups) { group in
                        groupSegment(group, in: bucket, width: max(4, width * Double(group.segments.count) / total))
                    }
                }
                .frame(width: geo.size.width, alignment: .leading)
                .clipped()
            }
        }
        .frame(height: barHeight)
    }

    /// One slot per note, drawn in one pass; slots wide enough get a 1pt gap.
    private func noteStrip(_ bucket: StudioTimeline.Bucket, width: Double) -> some View {
        let segments = bucket.segments
        let hovered = hoveredNoteID
        let selected = panels.selectedNoteID
        let colors = segments.map { seg in
            color(for: seg.kind).opacity(barOpacity(cited: seg.isCited, hovered: seg.id == hovered))
        }
        return Canvas { context, size in
            guard !segments.isEmpty, width > 0 else { return }
            let slot = width / Double(segments.count)
            let gap = slot >= 4 ? 1.0 : 0
            for index in segments.indices {
                let rect = CGRect(x: Double(index) * slot, y: 0, width: max(0.5, slot - gap), height: size.height)
                context.fill(Path(roundedRect: rect, cornerRadius: min(2, rect.width / 2)), with: .color(colors[index]))
            }
            for (index, seg) in segments.enumerated() where seg.id == hovered || seg.id == selected {
                // A mark is at least 5pt wide, so even a 1pt slot is visible.
                let markWidth = max(slot - gap, 5)
                let x = Double(index) * slot + (slot - gap) / 2 - markWidth / 2
                let rect = CGRect(x: max(0, x), y: 0, width: markWidth, height: size.height).insetBy(dx: 0.75, dy: 0.75)
                context.stroke(Path(roundedRect: rect, cornerRadius: 2),
                               with: .color(seg.id == selected ? Color.accentColor : Color.primary.opacity(0.85)),
                               lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                hoveredNoteID = StudioTimeline.noteIndex(at: point.x, count: segments.count, barWidth: width)
                    .map { segments[$0].id }
            case .ended:
                if let id = hoveredNoteID, segments.contains(where: { $0.id == id }) { hoveredNoteID = nil }
            }
        }
        .onTapGesture { location in
            if let index = StudioTimeline.noteIndex(at: location.x, count: segments.count, barWidth: width) {
                panels.open(segments[index].note)
            } else {
                panels.show(bucket)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Заметок: \(segments.count)")
        .accessibilityHint("Показать в списке заметок")
        .accessibilityAction { panels.show(bucket) }
    }

    private func groupSegment(_ group: StudioTimeline.Group, in bucket: StudioTimeline.Bucket, width: CGFloat) -> some View {
        let groupKey = "\(bucket.id.timeIntervalSince1970)-\(group.id)"
        return RoundedRectangle(cornerRadius: 3)
            .fill(color(for: group.kind).opacity(barOpacity(cited: group.isCited, hovered: hoveredKey == groupKey)))
            .frame(width: width)
            .overlay {
                if let id = panels.selectedNoteID, group.segments.contains(where: { $0.id == id }) {
                    RoundedRectangle(cornerRadius: 3).stroke(Color.accentColor, lineWidth: 2)
                } else if hoveredKey == groupKey {
                    RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.85), lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
            .onHover { trackHover(groupKey, $0) }
            .onTapGesture {
                if group.segments.count == 1 {
                    panels.open(group.segments[0].note)
                } else {
                    openGroupID = groupKey
                }
            }
            .help("\(group.kind.title): \(group.segments.count) (\(StudioTimeline.durationLabel(group.minutes)))")
            .popover(isPresented: Binding(
                get: { openGroupID == groupKey },
                set: { if !$0 { openGroupID = nil } }
            ), arrowEdge: .trailing) {
                groupPopover(group, label: bucketLabel(bucket.start))
            }
    }

    private func groupPopover(_ group: StudioTimeline.Group, label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(label) · \(group.kind.title) (\(group.segments.count))")
                .font(.system(size: 11, weight: .semibold))
                .padding(10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(group.segments.reversed()) { seg in
                        Button {
                            openGroupID = nil
                            panels.open(seg.note)
                        } label: {
                            HStack(spacing: 8) {
                                Text(seg.note.studioTitle)
                                    .lineLimit(1)
                                Spacer()
                                if seg.isCited {
                                    Image(systemName: "doc.text.fill")
                                        .foregroundStyle(.secondary)
                                        .help("В документе")
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .frame(width: 280)
    }

    private var barHeight: CGFloat {
        switch zoom {
        case .day, .week: 8
        case .month: 10
        case .year: 12
        }
    }

    /// Hovered bars brighten (uncited ones most) and get an outline so the
    /// pointer's target is visible before the click.
    private func barOpacity(cited: Bool, hovered: Bool) -> Double {
        switch (cited, hovered) {
        case (true, false): 1.0
        case (true, true): 0.8
        case (false, false): 0.35
        case (false, true): 0.7
        }
    }

    private func trackHover(_ key: String, _ inside: Bool) {
        if inside {
            hoveredKey = key
        } else if hoveredKey == key {
            hoveredKey = nil
        }
    }

    private func color(for kind: StudioTimeline.Kind) -> Color {
        switch kind {
        case .voice: .red
        case .text: .blue
        case .pdf: .green
        case .image: .orange
        }
    }

    private func rowHelp(_ bucket: StudioTimeline.Bucket) -> String {
        "Заметок: \(bucket.segments.count), в документе: \(bucket.citedCount). Показать в списке заметок"
    }

    private func bucketLabel(_ date: Date) -> String {
        switch zoom {
        case .day:
            return StudioNoteList.dayTitle(date)
        case .week:
            let end = Calendar.current.date(byAdding: .day, value: 6, to: date) ?? date
            return (date..<end).formatted(.interval.day().month(.abbreviated))
        case .month:
            return date.formatted(.dateTime.month(.wide))
        case .year:
            return date.formatted(.dateTime.year())
        }
    }
}

extension StudioWindowModel {
    /// A click on a timeline row: the note list scrolls to the period's newest day.
    func show(_ bucket: StudioTimeline.Bucket) { showDay(bucket.revealDate) }
}
