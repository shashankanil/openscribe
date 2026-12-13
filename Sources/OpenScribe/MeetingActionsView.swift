import AppKit
import OpenScribeInsights
import SwiftUI

// Meeting → Actions (mockup v2, screen 2): action items with per-item ticket creation, decisions with
// the Obsidian log, open questions and the parking lot. Nothing reaches a ticket platform until the
// user confirms it in `CreateTicketSheet`, one item at a time.

struct InsightsActionsView: View {
    let record: MeetingRecord
    let insights: MeetingInsights
    @ObservedObject var intelligence: MeetingIntelligence
    @ObservedObject var playback: MeetingPlayback
    var openSettings: (SettingsTopic) -> Void
    var narrow = false

    @State private var connected: Set<MeetingInsights.TicketPlatform> = []
    @State private var items: [String: MeetingMemory.Item] = [:]
    @State private var ticketItem: MeetingInsights.ActionItem?

    private var meetingID: String { record.id.uuidString }
    private func ref(_ item: MeetingInsights.ActionItem) -> String { "\(meetingID)/\(item.id)" }
    private func play(_ seconds: Double) { Task { await playback.play(meetingID: record.id, from: seconds) } }
    private func topicTitle(_ id: String?) -> String? { insights.topics.first { $0.id == id }?.title }
    private var people: MeetingPeople { MeetingPeople(record: record, insights: insights) }

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            actionItems(connected: connected)
            decisions.id("decisions")
            // Empty lists add a card that says nothing; show only what was left open.
            let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16)) : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
            layout {
                if !insights.openQuestions.isEmpty {
                    openList(title: "Open questions", items: insights.openQuestions, symbol: "questionmark.circle", verb: "Raised")
                        .frame(maxWidth: .infinity)
                }
                if !insights.parkingLot.isEmpty {
                    openList(title: "Parking lot", items: insights.parkingLot, symbol: "bookmark", verb: "Parked")
                        .frame(maxWidth: .infinity)
                }
            }
            if !insights.openQuestions.isEmpty || !insights.parkingLot.isEmpty {
                Text("Open questions and parked items come back in the pre-meeting brief with the same people.")
                    .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint)
            }
        }
        // The document also redraws on every keystroke. Read memory and credentials
        // only when the underlying insights, ticket connections or statuses change.
        .onChange(of: intelligence.insightsRevision, initial: true) { _, _ in
            connected = intelligence.connectedPlatforms()
            items = Dictionary(intelligence.memoryStore.load().items.map { ($0.ref, $0) },
                               uniquingKeysWith: { first, _ in first })
        }
        .sheet(item: $ticketItem) { item in
            CreateTicketSheet(record: record, insights: insights, item: item, intelligence: intelligence,
                              suggested: item.suggestedPlatform.flatMap { connected.contains($0) ? $0 : nil } ?? TicketSuggester.suggest(for: item, connected: connected),
                              openSettings: { openSettings(.tickets) })
        }
    }

    // MARK: Action items

    @ViewBuilder private func actionItems(connected: Set<MeetingInsights.TicketPlatform>) -> some View {
        let suggestions = insights.actionItems.filter { items[ref($0)]?.ticket == nil && TicketSuggester.suggest(for: $0, connected: connected) != nil }.count
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Action items").font(.system(size: 15, weight: .semibold))
                Text("\(insights.actionItems.count)").font(.system(size: 12)).foregroundStyle(FlowTheme.inkFaint)
                Spacer()
                if connected.isEmpty {
                    // One entry point for the whole list, instead of the same button on every row.
                    Button("Connect Linear, Jira or Plain…") { openSettings(.tickets) }.buttonStyle(.flow(.ghost, size: .small))
                        .help("Connect a tracker in Settings to create tickets from action items")
                } else {
                    Text("\(suggestions) ticket\(suggestions == 1 ? "" : "s") suggested · nothing is created until you confirm")
                        .font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint)
                }
            }
            if insights.actionItems.isEmpty {
                Text("No action items in this meeting.").font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted).flowCard(padding: 14)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(insights.actionItems.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Rectangle().fill(FlowTheme.line).frame(height: 1) }
                        ActionItemRow(item: item, topic: topicTitle(item.topicId), memory: items[ref(item)],
                                      ownerColor: item.owner.map(people.color) ?? FlowTheme.accent,
                                      connected: connected, onToggle: { done in intelligence.setItemStatus(done ? .resolved : .open, ref: ref(item)) },
                                      onPlay: play, onCreate: { ticketItem = item }, narrow: narrow)
                    }
                }
                .background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FlowTheme.line, lineWidth: 1))
            }
            ForEach(insights.carryOverResolutions.filter { $0.status == .resolved }, id: \.itemRef) { resolution in
                if let earlier = items[resolution.itemRef] {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(FlowTheme.success)
                        Text("Closed in this meeting:").font(.system(size: 12, weight: .semibold))
                        Text(earlier.text).font(.system(size: 12)).strikethrough().foregroundStyle(FlowTheme.inkMuted).lineLimit(1)
                        Text("· from \(earlier.meetingTitle), \(earlier.meetingDate.formatted(.dateTime.day().month(.abbreviated)))")
                            .font(.system(size: 12)).foregroundStyle(FlowTheme.inkFaint).lineLimit(1)
                    }
                    .padding(.leading, 4).help(resolution.evidence)
                }
            }
        }
    }

    // MARK: Decisions

    private var decisions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Decisions").font(.system(size: 15, weight: .semibold))
                Text("\(insights.decisions.count)").font(.system(size: 12)).foregroundStyle(FlowTheme.inkFaint)
                Spacer()
                if let error = intelligence.lastDecisionLogError {
                    FlowBadge(text: "Not logged", color: FlowTheme.warning, symbol: "exclamationmark.triangle").help(error)
                } else if let name = intelligence.decisionLogName, !insights.decisions.isEmpty {
                    FlowBadge(text: "Logged to \(name)", color: FlowTheme.success, symbol: "checkmark")
                } else if intelligence.decisionLogName == nil {
                    Button("Set up a decision log") { openSettings(.decisions) }.buttonStyle(.flow(.ghost, size: .small))
                }
            }
            if insights.decisions.isEmpty {
                Text("No decisions were made in this meeting.").font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted).flowCard(padding: 14)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(insights.decisions.enumerated()), id: \.element.id) { index, decision in
                        if index > 0 { Rectangle().fill(FlowTheme.line).frame(height: 1) }
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "flag").font(.system(size: 12, weight: .semibold)).foregroundStyle(FlowTheme.accent).padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(decision.text).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                if !decision.madeBy.isEmpty {
                                    Text(ListFormatter.localizedString(byJoining: people.names(decision.madeBy))).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint)
                                }
                            }
                            Spacer()
                            if let at = decision.at { PlayChip(seconds: at) { play(at) } }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                    }
                    if let note = intelligence.decisionNoteURL(for: record, insights: insights) {
                        Rectangle().fill(FlowTheme.line).frame(height: 1)
                        HStack(spacing: 10) {
                            Image(systemName: "doc.text").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(red: 0.49, green: 0.33, blue: 0.86))
                            Text(note.deletingPathExtension().lastPathComponent).font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted).lineLimit(1)
                            Spacer()
                            Button { openInObsidian(note) } label: { Label("Open in Obsidian", systemImage: "arrow.up.right.square") }
                                .buttonStyle(.flow(.ghost, size: .small))
                        }
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(FlowTheme.surfaceMuted)
                    }
                }
                .background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FlowTheme.line, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                Label("Decisions are written to your notes and never sent to Linear, Jira or Plain.", systemImage: "lock")
                    .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint)
            }
        }
    }

    /// Opens the note in Obsidian when it's installed, otherwise in the default Markdown app.
    private func openInObsidian(_ note: URL) {
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: note.path)]
        if let url = components.url, NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(note)
        }
    }

    // MARK: Open questions / parking lot

    private func openList(title: String, items: [MeetingInsights.OpenItem], symbol: String, verb: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text("\(items.count)").font(.system(size: 12)).foregroundStyle(FlowTheme.inkFaint)
                Spacer()
            }
            VStack(spacing: 0) {
                if items.isEmpty {
                    Text("Nothing left open.").font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Rectangle().fill(FlowTheme.line).frame(height: 1) }
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(red: 0.27, green: 0.47, blue: 0.70)).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.text).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            if let by = item.raisedBy { Text("\(verb) by \(people.name(by))").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint) }
                        }
                        Spacer()
                        if let at = item.at { PlayChip(seconds: at) { play(at) } }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 11)
                }
            }
            .background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FlowTheme.line, lineWidth: 1))
        }
    }
}

/// Speaker IDs from the summary (M1, S2) shown as the names and colours used in Talk time.
struct MeetingPeople {
    private let participation: MeetingParticipation

    init(record: MeetingRecord, insights: MeetingInsights?) {
        participation = MeetingParticipation(record: record, insights: insights)
    }

    private func index(of raw: String) -> Int? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return participation.rows.firstIndex { $0.speakerId == key }
            ?? participation.rows.firstIndex { participation.label($0).localizedCaseInsensitiveCompare(key) == .orderedSame }
    }

    func name(_ raw: String) -> String {
        index(of: raw).map { participation.label(participation.rows[$0]) } ?? raw
    }

    func names(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        return raw.map(name).filter { seen.insert($0.lowercased()).inserted }
    }

    func color(_ raw: String) -> Color {
        index(of: raw).map { InsightsStyle.speakerPalette[$0 % InsightsStyle.speakerPalette.count] } ?? FlowTheme.accent
    }
}

enum TicketPlatformStyle {
    static func name(_ platform: MeetingInsights.TicketPlatform) -> String {
        switch platform { case .linear: return "Linear"; case .jira: return "Jira"; case .plain: return "Plain" }
    }
    static func letter(_ platform: MeetingInsights.TicketPlatform) -> String { String(name(platform).prefix(1)) }
    static func color(_ platform: MeetingInsights.TicketPlatform) -> Color {
        switch platform {
        case .linear: return Color(red: 0.37, green: 0.40, blue: 0.85)
        case .jira: return Color(red: 0.15, green: 0.40, blue: 0.85)
        case .plain: return Color(red: 0.12, green: 0.12, blue: 0.12)
        }
    }
}

private struct PlatformMark: View {
    let platform: MeetingInsights.TicketPlatform
    var size: CGFloat = 16
    var body: some View {
        Text(TicketPlatformStyle.letter(platform)).font(.system(size: size * 0.56, weight: .bold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(TicketPlatformStyle.color(platform), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
    }
}

private struct ActionItemRow: View {
    let item: MeetingInsights.ActionItem
    let topic: String?
    let memory: MeetingMemory.Item?
    let ownerColor: Color
    let connected: Set<MeetingInsights.TicketPlatform>
    let onToggle: (Bool) -> Void
    let onPlay: (Double) -> Void
    let onCreate: () -> Void

    var narrow: Bool

    private var done: Bool { memory?.status == .resolved }
    private var suggestion: MeetingInsights.TicketPlatform? {
        if let platform = item.suggestedPlatform, connected.contains(platform) { return platform }
        return TicketSuggester.suggest(for: item, connected: connected)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button { onToggle(!done) } label: {
                Image(systemName: done ? "checkmark.square.fill" : "square").font(.system(size: 15))
                    .foregroundStyle(done ? FlowTheme.success : FlowTheme.inkFaint)
            }
            .buttonStyle(.plain).help(done ? "Mark as open" : "Mark as done").padding(.top, 1)
            VStack(alignment: .leading, spacing: 7) {
                Text(item.text).font(.system(size: 13.5)).strikethrough(done).foregroundStyle(done ? FlowTheme.inkMuted : FlowTheme.ink)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if let owner = item.owner {
                        HStack(spacing: 5) {
                            InitialsAvatar(name: owner, color: ownerColor, size: 16)
                            Text(owner).font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
                        }
                    }
                    chip(symbol: "calendar", text: item.due.flatMap(DueDate.short) ?? item.dueText ?? "No date set", faint: item.due == nil && item.dueText == nil)
                    if let at = item.at { PlayChip(seconds: at) { onPlay(at) } }
                    if let topic { Text(topic).font(.system(size: 12)).foregroundStyle(FlowTheme.inkFaint).lineLimit(1) }
                }
                if let from = item.carriedOverFrom {
                    Label("Carried over · \(from)", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(FlowTheme.warning)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(FlowTheme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                if narrow, hasTicketColumn { ticketColumn }
            }
            Spacer(minLength: 0)
            if !narrow, hasTicketColumn { ticketColumn }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
    }

    /// Without a connected tracker the list header offers the connection, so rows stay quiet.
    private var hasTicketColumn: Bool { memory?.ticket != nil || !connected.isEmpty }

    private func chip(symbol: String, text: String, faint: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9.5))
            Text(text).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(faint ? FlowTheme.inkFaint : FlowTheme.inkMuted)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    @ViewBuilder private var ticketColumn: some View {
        VStack(alignment: .trailing, spacing: 5) {
            if let ticket = memory?.ticket {
                Button {
                    if let url = URL(string: ticket.url) { NSWorkspace.shared.open(url) }
                } label: {
                    HStack(spacing: 5) {
                        PlatformMark(platform: ticket.platform)
                        Text(ticket.key).font(.system(size: 12, weight: .semibold))
                        Image(systemName: "arrow.up.right.square").font(.system(size: 10))
                    }
                    .foregroundStyle(FlowTheme.success)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(FlowTheme.success.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain).help("Open \(ticket.key) in \(TicketPlatformStyle.name(ticket.platform))")
                Text("Created from this meeting").font(.system(size: 11)).foregroundStyle(FlowTheme.success)
            } else if let suggestion {
                Button(action: onCreate) {
                    HStack(spacing: 6) { PlatformMark(platform: suggestion); Text("Create ticket…") }
                }
                .buttonStyle(.flow(.secondary, size: .small))
                Text(item.suggestionReason.map { "\(TicketPlatformStyle.name(suggestion)) · \($0)" } ?? TicketPlatformStyle.name(suggestion))
                    .font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint).lineLimit(1)
            } else {
                Button(action: onCreate) { Label("Create ticket…", systemImage: "plus") }.buttonStyle(.flow(.ghost, size: .small))
                Text("No platform suggested").font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint)
            }
        }
        .frame(minWidth: 150, alignment: .trailing)
    }
}

// MARK: - Create ticket sheet

struct CreateTicketSheet: View {
    let record: MeetingRecord
    let insights: MeetingInsights
    let item: MeetingInsights.ActionItem
    @ObservedObject var intelligence: MeetingIntelligence
    let suggested: MeetingInsights.TicketPlatform?
    var openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var platform: MeetingInsights.TicketPlatform = .linear
    @State private var title = ""
    @State private var destinations: [TicketDestination] = []
    @State private var destinationID: String?
    @State private var loadingDestinations = false
    @State private var people: [(id: String, name: String)] = []
    @State private var assigneeID: String?
    @State private var hasDue = false
    @State private var due = Date()
    @State private var customerEmail = ""
    @State private var customerName = ""
    @State private var creating = false
    @State private var error: String?

    private var connected: Set<MeetingInsights.TicketPlatform> { intelligence.connectedPlatforms() }
    private var destination: TicketDestination? { destinations.first { key($0) == destinationID } }
    private func key(_ destination: TicketDestination) -> String { destination.id + "|" + (destination.secondaryID ?? "") }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if connected.contains(platform) {
                form
            } else {
                FlowBanner(symbol: "link", tint: FlowTheme.accent, title: "\(TicketPlatformStyle.name(platform)) isn’t connected.",
                           detail: "Paste an API key in Settings → Meetings & AI. No app registration needed.") {
                    Button("Open Settings") { dismiss(); openSettings() }.buttonStyle(.flow(.secondary, size: .small))
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(FlowTheme.recording)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(22)
        .frame(width: 500)
        .background(FlowTheme.background)
        .onAppear(perform: setUp)
        .onChange(of: platform) { _, _ in Task { await loadDestinations() } }
        .onChange(of: destinationID) { _, _ in Task { await loadPeople() } }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            PlatformMark(platform: platform, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Create ticket").font(.system(size: 16, weight: .semibold))
                Text("From “\(record.title)”").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted).lineLimit(1)
            }
            Spacer()
            FlowTabs(items: MeetingInsights.TicketPlatform.allCases.map { (value: $0, title: TicketPlatformStyle.name($0)) }, selection: $platform)
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            field("Title") { TextField("Title", text: $title).flowField() }
            if platform != .plain {
                HStack(spacing: 12) {
                    field(platform == .linear ? "Team and project" : "Project and issue type") {
                        if loadingDestinations {
                            HStack { ProgressView().controlSize(.small); Text("Loading…").font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted) }
                                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 34)
                        } else {
                            Picker("", selection: $destinationID) {
                                Text("Choose…").tag(String?.none)
                                ForEach(destinations.indices, id: \.self) { index in
                                    let option = destinations[index]
                                    Text([option.name, option.secondaryName].compactMap { $0 }.joined(separator: " · ")).tag(Optional(key(option)))
                                }
                            }
                            .labelsHidden()
                        }
                    }
                }
                HStack(spacing: 12) {
                    field("Assignee") {
                        Picker("", selection: $assigneeID) {
                            Text(item.owner.map { "Unassigned (said: \($0))" } ?? "Unassigned").tag(String?.none)
                            ForEach(people.indices, id: \.self) { index in Text(people[index].name).tag(Optional(people[index].id)) }
                        }
                        .labelsHidden()
                    }
                    field("Due date") {
                        HStack {
                            Toggle("", isOn: $hasDue).labelsHidden().toggleStyle(.checkbox)
                            DatePicker("", selection: $due, displayedComponents: .date).labelsHidden().disabled(!hasDue)
                            Spacer(minLength: 0)
                        }
                        .frame(height: 30)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    field("Customer email") { TextField("name@company.com", text: $customerEmail).flowField() }
                    field("Customer name") { TextField("Optional", text: $customerName).flowField() }
                }
            }
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "link").font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted).padding(.top, 1)
                Text(item.at.map { "Description includes the meeting, the owner and deadline as said, and a link that plays the recording from \(InsightsStyle.stamp($0))." }
                     ?? "Description includes the meeting, the owner and the deadline as said.")
                    .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 11.5, weight: .medium)).foregroundStyle(FlowTheme.inkMuted)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack {
            Text("Nothing is sent to \(TicketPlatformStyle.name(platform)) until you press Create.")
                .font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Cancel") { dismiss() }.buttonStyle(.flow(.secondary)).keyboardShortcut(.cancelAction)
            Button(action: create) {
                if creating { ProgressView().controlSize(.small) } else { Text("Create in \(TicketPlatformStyle.name(platform))") }
            }
            .buttonStyle(.flow(.primary))
            .keyboardShortcut(.defaultAction)
            .disabled(!canCreate || creating)
        }
    }

    private var canCreate: Bool {
        guard connected.contains(platform), !title.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch platform {
        case .plain: return customerEmail.contains("@")
        case .linear, .jira: return destination != nil
        }
    }

    private func setUp() {
        platform = suggested ?? connected.sorted { $0.rawValue < $1.rawValue }.first ?? .linear
        title = String(item.text.prefix(250))
        if let iso = item.due, let date = Self.isoDay.date(from: iso) { due = date; hasDue = true }
        let invitee = record.invitees?.first { invitee in
            guard let owner = item.owner?.lowercased() else { return false }
            return invitee.name.lowercased() == owner || invitee.name.lowercased().hasPrefix(owner + " ")
        }
        customerEmail = invitee?.email ?? ""
        customerName = invitee?.name ?? ""
        Task { await loadDestinations() }
    }

    private func loadDestinations() async {
        error = nil
        destinations = []; destinationID = nil; people = []; assigneeID = nil
        guard platform != .plain, let connector = intelligence.connector(for: platform) else { return }
        loadingDestinations = true
        defer { loadingDestinations = false }
        do {
            let loaded = try await connector.destinations()
            destinations = loaded
            let defaults = intelligence.ticketDefaults
            let preferred = platform == .linear ? defaults.linearTeam : defaults.jiraProject
            let pick = loaded.first { !preferred.isEmpty && ($0.id == preferred || $0.name.hasPrefix(preferred + " ")) && $0.secondaryID == nil }
                ?? loaded.first { !preferred.isEmpty && ($0.id == preferred || $0.name.hasPrefix(preferred + " ")) }
                ?? (loaded.count == 1 ? loaded.first : nil)
            destinationID = pick.map(key)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadPeople() async {
        people = []; assigneeID = nil
        guard let destination, let connector = intelligence.connector(for: platform) else { return }
        do {
            if let linear = connector as? LinearConnector {
                people = try await linear.users(teamID: destination.id)
            } else if let jira = connector as? JiraConnector {
                people = try await jira.assignableUsers(projectKey: destination.id, query: item.owner ?? "")
            }
            // Pre-select the person who was given the item, when the name matches exactly one account.
            if let owner = item.owner?.lowercased() {
                let matches = people.filter { $0.name.lowercased() == owner || $0.name.lowercased().hasPrefix(owner + " ") }
                if matches.count == 1 { assigneeID = matches[0].id }
            }
        } catch {
            // The assignee is optional; the ticket can still be created unassigned.
            people = []
        }
    }

    private func create() {
        var draft = TicketDraft(actionItem: item, meetingID: record.id.uuidString, meetingTitle: record.title, meetingDate: record.createdAt,
                                platform: platform, destination: platform == .plain ? TicketDestination(id: "plain", name: "Plain") : destination,
                                context: insights.topics.first { $0.id == item.topicId }?.summary)
        draft.title = title.trimmingCharacters(in: .whitespaces)
        draft.assigneeID = assigneeID
        draft.dueDate = hasDue ? Self.isoDay.string(from: due) : nil
        if platform == .plain {
            draft.customerEmail = customerEmail.trimmingCharacters(in: .whitespaces)
            draft.customerName = customerName.isEmpty ? nil : customerName
        }
        creating = true
        error = nil
        Task {
            defer { creating = false }
            do {
                _ = try await intelligence.createTicket(draft)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private static let isoDay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}
