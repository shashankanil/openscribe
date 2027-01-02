import Charts
import OpenScribeInsights
import SwiftUI

// The meeting page: timeline, names, project updates and people. Every part uses the same
// `MeetingOutline`, so one colour always means the same project or topic.

enum MeetingTab { case notes, transcript, people }

/// The discussions of a meeting under the project or topic they belong to. Summaries without groups
/// (all older ones) get one section per discussion.
struct MeetingOutline {
    struct Section: Identifiable {
        let id: String
        let title: String
        let update: String?
        let color: Color
        var topics: [MeetingInsights.Topic]
        /// False when the section is a single discussion that belongs to no project or topic.
        let isGroup: Bool
        var seconds: Double { topics.reduce(0) { $0 + $1.end - $1.start } }
    }

    private(set) var sections: [Section] = []
    let topics: [MeetingInsights.Topic]
    let duration: Double
    let title: String

    init(record: MeetingRecord, insights: MeetingInsights) {
        topics = insights.topics
        duration = max(record.duration, topics.map(\.end).max() ?? 0, record.segments.map { $0.start + $0.duration }.max() ?? 0, 1)
        title = insights.groupBy == "project" ? "Project updates" : "What was discussed"
        for topic in topics {
            let group = insights.groups?.first { $0.id == topic.groupId }
            let id = group?.id ?? topic.id
            if let index = sections.firstIndex(where: { $0.id == id }) { sections[index].topics.append(topic); continue }
            sections.append(Section(id: id, title: group?.title ?? topic.title, update: group?.update ?? topic.line ?? topic.summary,
                                    color: Self.color(sections.count), topics: [topic], isGroup: group != nil))
        }
    }

    var hasGroups: Bool { sections.contains(where: \.isGroup) }

    func topic(at seconds: Double) -> MeetingInsights.Topic? { topics.last { $0.start <= seconds } ?? topics.first }
    func section(of topic: MeetingInsights.Topic) -> Section? { sections.first { $0.topics.contains { $0.id == topic.id } } }
    func section(topicID: String?, at seconds: Double?) -> Section? {
        (topics.first { $0.id == topicID } ?? seconds.flatMap(topic(at:))).flatMap(section(of:))
    }

    /// Use the same discussion boundaries for both talk-time charts. Only the display is split.
    func splitAtDiscussions(_ turns: [SpeakerTurn]) -> [SpeakerTurn] {
        guard topics.count > 1 else { return turns }
        let boundaries = topics.dropFirst().map(\.start)
        var parts: [SpeakerTurn] = []
        for var turn in turns {
            for boundary in boundaries where boundary > turn.start && boundary < turn.end {
                var part = turn
                part.end = boundary
                parts.append(part)
                turn.start = boundary
            }
            parts.append(turn)
        }
        return parts
    }

    private static let palette: [Color] = [(0x70, 0x99, 0xbf), (0xd2, 0xa3, 0x65), (0x90, 0xac, 0x9b), (0xb2, 0x82, 0x98),
                                           (0xc9, 0x82, 0x65), (0x8b, 0x88, 0xbc), (0x6d, 0xae, 0xad), (0xb4, 0xaa, 0x6c)]
        .map { Color(red: Double($0.0) / 255, green: Double($0.1) / 255, blue: Double($0.2) / 255) }

    /// There is no limit on projects: after the chosen colours come equally quiet ones, spread around the wheel.
    private static func color(_ index: Int) -> Color {
        palette.indices.contains(index) ? palette[index]
            : Color(hue: (Double(index) * 0.382).truncatingRemainder(dividingBy: 1), saturation: 0.32, brightness: 0.66 + 0.08 * Double(index % 3))
    }

    static func minutes(_ seconds: Double) -> String { seconds < 60 ? "<1m" : "\(Int((seconds / 60).rounded()))m" }
}

extension View {
    /// `flowCard` for long lists. Its shadow would also be drawn for every line and bar inside, which is slow.
    func listCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return background(FlowTheme.surface, in: shape).clipShape(shape).overlay(shape.stroke(FlowTheme.line, lineWidth: 1))
    }
}

struct SectionDot: View {
    let color: Color
    var body: some View { RoundedRectangle(cornerRadius: 2.5).fill(color).frame(width: 9, height: 9) }
}

private struct Stripes: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            for x in stride(from: rect.minX - rect.height, to: rect.maxX, by: 7) {
                path.move(to: CGPoint(x: x, y: rect.maxY)); path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            }
        }
    }
}

private extension Chart {
    /// Only the marks: no axes, legend or padding.
    func bare(_ domain: ClosedRange<Double>) -> some View {
        chartXScale(domain: domain).chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
    }
}

// MARK: - Timeline

struct MeetingTimeline<Trailing: View>: View {
    let outline: MeetingOutline
    var playhead: Double?
    /// Opens a section, and one of its discussions when a block was clicked.
    let open: (MeetingOutline.Section, MeetingInsights.Topic?) -> Void
    @ViewBuilder var trailing: () -> Trailing
    @State private var pointed: MeetingInsights.Topic?
    @State private var lit: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionHeading(title: "Timeline", trailing: trailing)
            band.frame(height: 30)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay { card }
                .zIndex(1)
            HStack(spacing: 5) {
                Text(InsightsStyle.stamp(0)).monospacedDigit()
                Spacer()
                if outline.topics.contains(where: { $0.sideDiscussion == true }) {
                    RoundedRectangle(cornerRadius: 2.5).fill(FlowTheme.inkMuted).frame(width: 9, height: 9)
                        .overlay { Stripes().stroke(.white.opacity(0.6), lineWidth: 1.5) }.clipped()
                    Text("Side discussion")
                    Spacer()
                }
                Text(InsightsStyle.stamp(outline.duration)).monospacedDigit()
            }
            .font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint)
            // Without groups, the list below already names each colour.
            if outline.hasGroups {
                SettingsFlow(spacing: 14) {
                    ForEach(outline.sections.sorted { $0.seconds > $1.seconds }) { section in
                        Button { open(section, nil) } label: {
                            HStack(spacing: 6) {
                                SectionDot(color: section.color)
                                Text(section.title).foregroundStyle(lit == section.id ? FlowTheme.accent : FlowTheme.ink)
                                Text(MeetingOutline.minutes(section.seconds)).monospacedDigit().foregroundStyle(FlowTheme.inkFaint)
                            }
                            .font(.system(size: 12, weight: .medium)).lineLimit(1).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { lit = $0 ? section.id : nil }
                    }
                }
            }
        }
    }

    private var band: some View {
        Chart {
            ForEach(outline.topics) { topic in
                let section = outline.section(of: topic)
                BarMark(xStart: .value("Start", topic.start), xEnd: .value("End", topic.end))
                    .foregroundStyle(section?.color ?? FlowTheme.inkFaint)
                    .opacity(lit == nil || lit == section?.id ? 1 : 0.3)
                    .accessibilityLabel([section?.isGroup == true ? section?.title : nil, topic.title].compactMap { $0 }.joined(separator: ", "))
                    .accessibilityValue("\(InsightsStyle.stamp(topic.start)) to \(InsightsStyle.stamp(topic.end))")
            }
        }
        .bare(0...outline.duration)
        .background(FlowTheme.surfaceMuted)
        .chartOverlay { proxy in
            ZStack(alignment: .topLeading) {
                ForEach(outline.topics) { topic in
                    let start = proxy.position(forX: topic.start) ?? 0, width = max(0, (proxy.position(forX: topic.end) ?? 0) - start)
                    ZStack(alignment: .leading) {
                        if topic.sideDiscussion == true { Stripes().stroke(.white.opacity(0.35), lineWidth: 2.5) }
                        if topic.start > 0 { Rectangle().fill(.white).frame(width: 1.5) }
                        if pointed?.id == topic.id { Rectangle().strokeBorder(FlowTheme.ink, lineWidth: 2) }
                    }
                    .frame(width: width, alignment: .leading).clipped().offset(x: start)
                }
                if let playhead { Rectangle().fill(FlowTheme.ink).frame(width: 2).offset(x: proxy.position(forX: playhead) ?? 0) }
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let point) = phase { pointed = topic(at: point, proxy) } else { pointed = nil }
                    }
                    .onTapGesture { point in
                        if let topic = topic(at: point, proxy), let section = outline.section(of: topic) { open(section, topic) }
                    }
            }
        }
    }

    private func topic(at point: CGPoint, _ proxy: ChartProxy) -> MeetingInsights.Topic? {
        proxy.value(atX: point.x, as: Double.self).flatMap(outline.topic(at:))
    }

    @ViewBuilder private var card: some View {
        if let topic = pointed, let section = outline.section(of: topic) {
            GeometryReader { area in
                let width = min(290, area.size.width)
                let middle = area.size.width * CGFloat((topic.start + topic.end) / 2 / outline.duration)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        SectionDot(color: section.color)
                        Text([section.isGroup ? section.title : nil, "\(InsightsStyle.stamp(topic.start)) – \(InsightsStyle.stamp(topic.end))",
                              MeetingOutline.minutes(topic.end - topic.start)].compactMap { $0 }.joined(separator: " · ")).lineLimit(1)
                    }
                    .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                    Text(topic.title).font(.system(size: 13, weight: .semibold))
                    if let line = topic.line { Text(line).font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted) }
                    if topic.sideDiscussion == true { Text("Side discussion").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 13).padding(.vertical, 11)
                .frame(width: width, alignment: .leading)
                .background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FlowTheme.line))
                .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
                .offset(x: min(max(0, middle - width / 2), area.size.width - width), y: 38)
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Names

/// A voice's name. A guess reads "Speaker 2 (Farah) ?" and becomes a name only when the user accepts it.
struct VoiceName: View {
    let label: String
    var name: String?
    var guess: String?
    var boxed = false
    /// Nil removes the name or the guess.
    let onName: (String?) -> Void
    @State private var hovering = false
    @State private var naming = false
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 4) {
            Button { draft = guess ?? name ?? ""; naming = true } label: {
                Text(guess.map { "\(label) (\($0))" } ?? label).lineLimit(1).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(guess == nil ? "Name this voice" : "A guess. Click to edit it.")
            .popover(isPresented: $naming) { editor }
            if let guess {
                // The buttons take the place of the question mark, so nothing moves under the pointer.
                ZStack(alignment: .leading) {
                    Text("?").fontWeight(.bold).foregroundStyle(FlowTheme.accent).opacity(hovering ? 0 : 1).accessibilityHidden(true)
                    HStack(spacing: 2) {
                        choice("checkmark", "Accept \(guess)", FlowTheme.success) { onName(guess) }
                        choice("xmark", "Not \(guess)", FlowTheme.inkMuted) { onName(nil) }
                    }
                    .opacity(hovering ? 1 : 0)
                }
            }
        }
        .padding(.leading, boxed ? 10 : 0).padding(.trailing, boxed ? (guess == nil ? 10 : 4) : 0).padding(.vertical, boxed ? 4 : 0)
        .overlay {
            if boxed {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(guess == nil ? FlowTheme.line : FlowTheme.inkFaint, style: StrokeStyle(lineWidth: 1, dash: guess == nil ? [] : [3, 2.5]))
            }
        }
        .onHover { hovering = $0 }
    }

    private func choice(_ symbol: String, _ help: String, _ tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .bold)).foregroundStyle(tint).frame(width: 17, height: 17)
                .background(FlowTheme.surfaceHover, in: RoundedRectangle(cornerRadius: 5)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Who is this voice?").font(.system(size: 13, weight: .semibold))
            TextField("Name", text: $draft).flowField().frame(width: 220).onSubmit(save)
            Text("This name is saved for this meeting. Enable Remember voices to recognize this speaker in future meetings.")
                .font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted).frame(width: 220, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if guess != nil { Button("Not \(guess ?? "")") { onName(nil); naming = false }.buttonStyle(.flow(.ghost, size: .small)) }
                Spacer()
                Button("Cancel") { naming = false }.buttonStyle(.flow(.ghost, size: .small))
                Button("Save", action: save).buttonStyle(.flow(.primary, size: .small)).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
    }

    private func save() {
        let name = draft.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        onName(name)
        naming = false
    }
}

/// "5 names are guesses  Accept all  Check names"
struct GuessLine: View {
    let people: MeetingParticipation
    var check: (() -> Void)?
    let onNames: ([String: String?]) -> Void

    var body: some View {
        let count = people.guesses.count
        if count > 0 {
            HStack(spacing: 14) {
                Text(count == 1 ? "1 name is a guess" : "\(count) names are guesses").foregroundStyle(FlowTheme.inkMuted)
                Button(count == 1 ? "Accept it" : "Accept all") { onNames(people.guesses) }
                if let check { Button(count == 1 ? "Check name" : "Check names", action: check) }
            }
            .buttonStyle(.plain).foregroundStyle(FlowTheme.accent).fontWeight(.medium).font(.system(size: 12))
        }
    }
}

// MARK: - Project updates

struct MeetingUpdates: View {
    let outline: MeetingOutline
    @Binding var expanded: Set<String>
    let play: (Double) -> Void
    let openTranscript: (MeetingInsights.Topic) -> Void

    private func canExpand(_ section: MeetingOutline.Section) -> Bool { section.isGroup || section.topics.contains { $0.points?.isEmpty == false } }

    var body: some View {
        let expandable = Set(outline.sections.filter(canExpand).map(\.id))
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: outline.title, detail: "\(outline.sections.count)") {
                if !expandable.isEmpty {
                    let all = expandable.isSubset(of: expanded)
                    Button(all ? "Collapse all" : "Expand all") { expanded = all ? [] : expandable }
                        .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(FlowTheme.accent)
                }
            }
            VStack(spacing: 0) {
                ForEach(Array(outline.sections.enumerated()), id: \.element.id) { index, section in
                    if index > 0 { Rectangle().fill(FlowTheme.line).frame(height: 1) }
                    row(section).id(section.id)
                }
            }
            .listCard()
        }
    }

    private func row(_ section: MeetingOutline.Section) -> some View {
        let open = expanded.contains(section.id)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                SectionDot(color: section.color)
                if canExpand(section) {
                    Button { if open { expanded.remove(section.id) } else { expanded.insert(section.id) } } label: {
                        HStack(spacing: 7) {
                            Text(section.title).font(.system(size: 13.5, weight: .semibold))
                            Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(FlowTheme.inkFaint)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityValue(open ? "Expanded" : "Collapsed")
                } else {
                    Text(section.title).font(.system(size: 13.5, weight: .semibold)).textSelection(.enabled)
                }
                Spacer(minLength: 8)
                Text([section.isGroup ? "\(section.topics.count) discussion\(section.topics.count == 1 ? "" : "s")" : nil,
                      MeetingOutline.minutes(section.seconds)].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(FlowTheme.inkFaint).fixedSize()
                if !section.isGroup, let start = section.topics.first?.start { PlayChip(seconds: start) { play(start) } }
            }
            if let update = section.update, !update.isEmpty {
                Text(update).font(.system(size: 13)).lineSpacing(2).foregroundStyle(FlowTheme.inkMuted).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 17)
            }
            if open {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(section.topics) { topic in discussion(topic, in: section).id(topic.id) }
                }
                .padding(.leading, 17).padding(.top, 6)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 13)
    }

    private func discussion(_ topic: MeetingInsights.Topic, in section: MeetingOutline.Section) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if section.isGroup {
                HStack(spacing: 8) {
                    Text(topic.title).font(.system(size: 13, weight: .medium))
                    if topic.sideDiscussion == true { Text("Side discussion").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint) }
                    Spacer(minLength: 8)
                    Button("Transcript") { openTranscript(topic) }.buttonStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(FlowTheme.accent)
                    PlayChip(seconds: topic.start) { play(topic.start) }
                }
                let line = topic.line ?? topic.summary
                if !line.isEmpty { Text(line).font(.system(size: 12.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            }
            ForEach(Array((topic.points ?? []).enumerated()), id: \.offset) { _, point in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("•").foregroundStyle(FlowTheme.inkFaint)
                    Text(point.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if let at = point.at { PlayChip(seconds: at) { play(at) } }
                }
                .font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted)
            }
        }
    }
}

/// One decision, blocker or question: its project or topic, the text, and where it was said.
struct OutcomeRow: View {
    let section: MeetingOutline.Section?
    let text: String
    var detail: String?
    let at: Double?
    let narrow: Bool
    let play: (Double) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
            layout {
                if let section {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        SectionDot(color: section.color)
                        Text(section.isGroup ? section.title : section.topics.first?.shortTitle ?? section.title).lineLimit(narrow ? 1 : 2)
                    }
                    .font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted).help(section.title)
                    .frame(width: narrow ? nil : 116, alignment: .leading)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(text).font(.system(size: 13.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let detail { Text(detail).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint) }
                }
            }
            Spacer(minLength: 0)
            if let at { PlayChip(seconds: at) { play(at) } }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}

// MARK: - People

struct MeetingPeopleView: View {
    let record: MeetingRecord
    let insights: MeetingInsights?
    let people: MeetingParticipation
    let outline: MeetingOutline?
    /// Who spoke when. Empty when voices weren't separated.
    let turns: [SpeakerTurn]
    var playhead: Double?
    let open: (MeetingOutline.Section, MeetingInsights.Topic?) -> Void
    let play: (Double) -> Void
    let onNames: ([String: String?]) -> Void
    @State private var totals = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !people.guesses.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("A name with a question mark is a guess. Point at it to accept or remove it, or click any name to edit it.")
                        .font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted)
                    GuessLine(people: people, onNames: onNames)
                }
            }
            if let outline, !outline.topics.isEmpty { MeetingTimeline(outline: outline, playhead: playhead, open: open) { EmptyView() } }
            talkTime
            attendance
        }
    }

    private var talkTime: some View {
        let lanes = !people.estimated && !turns.isEmpty
        let spoken = Dictionary(grouping: outline?.splitAtDiscussions(turns) ?? turns, by: \.speakerId)
        let longest = people.rows.first?.seconds ?? 1
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "Talk time", detail: people.estimated ? "Estimated by audio source"
                           : "\(people.rows.count) speaker\(people.rows.count == 1 ? "" : "s")") {
                if lanes { FlowTabs(items: [(false, "When"), (true, "Total")], selection: $totals) }
            }
            VStack(spacing: 0) {
                ForEach(Array(people.rows.enumerated()), id: \.element.speakerId) { index, entry in
                    if index > 0 { Rectangle().fill(FlowTheme.line).frame(height: 1) }
                    let color = InsightsStyle.speakerPalette[index % InsightsStyle.speakerPalette.count]
                    let mine = spoken[entry.speakerId] ?? []
                    VStack(alignment: .leading, spacing: 9) {
                        HStack(spacing: 8) {
                            InitialsAvatar(name: people.label(entry), color: color)
                            // Names are saved with the summary, so they can be changed once it exists.
                            if people.estimated || insights == nil {
                                Text(people.label(entry)).lineLimit(1)
                            } else {
                                VoiceName(label: people.label(entry), name: entry.name, guess: people.guesses[entry.speakerId], boxed: true) { onNames([entry.speakerId: $0]) }
                                if entry.speakerId == people.userID && people.label(entry) != "You" {
                                    Text("(you)").font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(FlowFormat.duration(entry.seconds)).monospacedDigit().foregroundStyle(FlowTheme.inkMuted)
                            Text(entry.share < 0.005 ? "<1%" : entry.share.formatted(.percent.precision(.fractionLength(0))))
                                .fontWeight(.semibold).monospacedDigit().frame(minWidth: 36, alignment: .trailing)
                        }
                        .font(.system(size: 12.5))
                        if lanes && !totals { lane(mine) } else { total(entry, turns: mine, color: color, longest: longest) }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                }
            }
            .listCard()
            Text(people.estimated ? "Based on transcript sections. A source can include several people or pauses."
                 : lanes && !totals ? "Colours match the timeline. Click a block to play it. Voices can overlap, so times are estimates."
                 : "Longest first. Voices can overlap, so times are estimates.")
                .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint)
        }
    }

    private func color(at seconds: Double) -> Color { outline?.section(topicID: nil, at: seconds)?.color ?? FlowTheme.accent }

    private func lane(_ turns: [SpeakerTurn]) -> some View {
        let duration = outline?.duration ?? max(record.duration, 1)
        return Chart(Array(turns.enumerated()), id: \.offset) { _, turn in
            // A short reply still gets a visible block.
            BarMark(xStart: .value("Start", turn.start), xEnd: .value("End", max(turn.end, turn.start + duration / 400)))
                .foregroundStyle(color(at: turn.start))
                .accessibilityLabel("Spoke at \(InsightsStyle.stamp(turn.start))")
        }
        .bare(0...duration)
        .chartOverlay { proxy in
            Color.clear.contentShape(Rectangle()).onTapGesture { point in
                guard let seconds = proxy.value(atX: point.x, as: Double.self) else { return }
                // The nearest block, since some are only a few points wide.
                if let turn = turns.min(by: { distance($0, seconds) < distance($1, seconds) }), distance(turn, seconds) < duration / 100 {
                    play(min(max(seconds, turn.start), turn.end))
                }
            }
        }
        .frame(height: 16).background(FlowTheme.surfaceMuted).clipShape(RoundedRectangle(cornerRadius: 3))
    }

    private func distance(_ turn: SpeakerTurn, _ seconds: Double) -> Double { max(turn.start - seconds, seconds - turn.end, 0) }

    /// How long someone spoke, split by what they spoke about when that is known.
    private func total(_ entry: MeetingInsights.TalkTime, turns: [SpeakerTurn], color: Color, longest: Double) -> some View {
        var secondsBySection: [String: Double] = [:]
        for turn in turns {
            if let section = outline?.section(topicID: nil, at: turn.start) {
                secondsBySection[section.id, default: 0] += turn.end - turn.start
            }
        }
        let parts: [(id: String, title: String, color: Color, seconds: Double)] = (outline?.sections ?? []).compactMap { section in
            guard let seconds = secondsBySection[section.id] else { return nil }
            return (section.id, section.title, section.color, seconds)
        }
        return Chart(parts.isEmpty ? [("all", "Spoke", color, entry.seconds)] : parts, id: \.id) { part in
            BarMark(x: .value("Time", part.seconds)).foregroundStyle(part.color)
                .accessibilityLabel(part.title).accessibilityValue(InsightsStyle.stamp(part.seconds))
        }
        .bare(0...max(longest, 1))
        .frame(height: 10).background(FlowTheme.surfaceMuted).clipShape(RoundedRectangle(cornerRadius: 3))
    }

    @ViewBuilder private var attendance: some View {
        // Until the names are checked, someone marked absent may be one of the guesses.
        if let insights, let invitees = record.invitees, !invitees.isEmpty, people.guesses.isEmpty {
            let missing = AttendanceMatcher.noShows(insights.attendees, invitees: invitees).map(\.name)
            let absent = missing.isEmpty ? "" : " \(ListFormatter.localizedString(byJoining: missing)) didn’t."
            Label("\(invitees.count - missing.count) of \(invitees.count) invitees joined.\(absent)", systemImage: "checkmark")
                .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
        }
    }
}
