import AppKit
import SwiftUI
import WimmDomain
import WimmInfrastructure

/// The «Таймлайн» panel: a column of days (or weeks, months, years — the zoom),
/// newest first. Each row's bar is the period's notes by kind, its length the
/// time to read and listen. A click on the row's label scrolls the note list to
/// that period (`StudioWindowModel.showDay`); a click on a segment opens the
/// note (`StudioWindowModel.open`).
struct StudioTimelineView: View {
    let notes: [StudioLibraryNote]
    let revision: UInt64
    let document: PersonalDocument?
    let panels: StudioWindowModel

    @AppStorage("WimmStudio.timelineZoom") private var zoomRaw = StudioTimeline.Zoom.day.rawValue
    @AppStorage("WimmStudio.timelineCitedOnly") private var citedOnly = false
    @State private var timeline: StudioTimeline?
    @State private var openGroupID: String?
    @State private var hoveredKey: String?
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
            if let timeline {
                column(timeline)
            } else {
                Spacer()
                ProgressView().controlSize(.small)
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
            timeline = await Task.detached(priority: .userInitiated) {
                StudioTimeline(notes: notes, zoom: zoom, citedMetadataNames: cited, citedOnly: citedOnly)
            }.value
        }
    }

    private func column(_ timeline: StudioTimeline) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1, pinnedViews: [.sectionHeaders]) {
                    ForEach(sectionRuns(timeline.buckets), id: \.start) { run in
                        Section {
                            ForEach(run.buckets) { bucket in
                                bucketRow(bucket, maxMinutes: timeline.longestBucketMinutes)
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
            Text("Длина — время на чтение и прослушивание")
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

    private func bucketRow(_ bucket: StudioTimeline.Bucket, maxMinutes: Double) -> some View {
        let selected = panels.selectedNoteID.map { id in bucket.segments.contains { $0.id == id } } ?? false
        let rowKey = "row-\(bucket.id.timeIntervalSince1970)"
        return VStack(alignment: .leading, spacing: 5) {
            Button { panels.show(bucket) } label: {
                HStack(alignment: .firstTextBaseline) {
                    Text(bucketLabel(bucket.start))
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(StudioTimeline.durationLabel(bucket.minutes))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(rowHelp(bucket))
            .accessibilityLabel("\(bucketLabel(bucket.start)), \(StudioTimeline.durationLabel(bucket.minutes))")
            .accessibilityHint("Показать в списке заметок")

            bar(bucket, maxMinutes: maxMinutes)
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

    private func bar(_ bucket: StudioTimeline.Bucket, maxMinutes: Double) -> some View {
        GeometryReader { geo in
            let individual = zoom.showsIndividualNotes && CGFloat(bucket.segments.count) * 4 - 1 <= geo.size.width
            let count = individual ? bucket.segments.count : bucket.groups.count
            let floor: CGFloat = individual ? 3 : 4
            let available = max(0, geo.size.width - CGFloat(max(0, count - 1)))
            let target = max(CGFloat(count) * floor, maxMinutes > 0 ? available * bucket.minutes / maxMinutes : 0)
            let unit = bucket.minutes > 0 ? max(0, target - CGFloat(count) * floor) / bucket.minutes : 0
            HStack(spacing: 1) {
                // Dense buckets cannot offer one useful 3pt target per note. Use the
                // existing groups and their lazy note picker instead of clipped thousands of views.
                if individual {
                    ForEach(bucket.segments) { seg in
                        segment(seg, width: floor + seg.minutes * unit)
                    }
                } else {
                    ForEach(bucket.groups) { group in
                        groupSegment(group, in: bucket, width: floor + group.minutes * unit)
                    }
                }
            }
            .frame(width: geo.size.width, alignment: .leading)
            .clipped()
        }
        .frame(height: barHeight)
    }

    private func segment(_ seg: StudioTimeline.Segment, width: CGFloat) -> some View {
        let segKey = "seg-\(seg.id.uuidString)"
        return Button { panels.open(seg.note) } label: {
            RoundedRectangle(cornerRadius: 2)
                .fill(color(for: seg.kind).opacity(barOpacity(cited: seg.isCited, hovered: hoveredKey == segKey)))
                .overlay {
                    if panels.selectedNoteID == seg.id {
                        RoundedRectangle(cornerRadius: 2).stroke(Color.accentColor, lineWidth: 2)
                    } else if hoveredKey == segKey {
                        RoundedRectangle(cornerRadius: 2).stroke(Color.primary.opacity(0.85), lineWidth: 1.5)
                    }
                }
                .frame(width: width)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { trackHover(segKey, $0) }
        .help("\(seg.note.studioTitle) (\(StudioTimeline.durationLabel(seg.minutes)))")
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
    /// pointer's target is visible before the click, even on 3pt slivers.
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
