import AppKit
import OpenScribeInsights
import SwiftUI

// The Claude Code summary of one meeting, as approved in the v2 mockups (screen 1 and 3):
// status banner, TL;DR, key numbers, a flat horizontal topic timeline, talk time, tone and follow-up drafts.

// MARK: - Shared bits

enum InsightsStyle {
    static func sentimentColor(_ sentiment: MeetingInsights.Topic.Sentiment) -> Color {
        switch sentiment {
        case .agreement: return Color(red: 0.24, green: 0.62, blue: 0.47)
        case .positive: return Color(red: 0.55, green: 0.74, blue: 0.42)
        case .mixed: return Color(red: 0.86, green: 0.62, blue: 0.24)
        case .neutral: return Color(red: 0.70, green: 0.68, blue: 0.62)
        case .tense: return Color(red: 0.84, green: 0.36, blue: 0.33)
        }
    }

    static func sentimentLabel(_ sentiment: MeetingInsights.Topic.Sentiment) -> String {
        switch sentiment {
        case .agreement: return "Agreement"
        case .positive: return "Positive"
        case .mixed: return "Mixed"
        case .neutral: return "Neutral"
        case .tense: return "Tense"
        }
    }

    static let speakerPalette: [Color] = [
        Color(red: 0.68, green: 0.32, blue: 0.10), Color(red: 0.27, green: 0.47, blue: 0.70), Color(red: 0.30, green: 0.58, blue: 0.40),
        Color(red: 0.52, green: 0.38, blue: 0.68), Color(red: 0.75, green: 0.55, blue: 0.20), Color(red: 0.40, green: 0.55, blue: 0.58),
    ]

    static func initials(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "?" }
        let parts = name.split(separator: " ").prefix(2)
        return parts.count > 1 ? parts.map { String($0.prefix(1)) }.joined().uppercased() : String(name.prefix(1)).uppercased()
    }

    static func stamp(_ seconds: Double) -> String { MeetingSegment.timestamp(seconds) }
}

/// "▸ 09:12" — plays the meeting from that moment.
struct PlayChip: View {
    let seconds: Double
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "play.fill").font(.system(size: 7, weight: .bold))
                Text(InsightsStyle.stamp(seconds)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
            }
            .foregroundStyle(FlowTheme.inkMuted)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Play from \(InsightsStyle.stamp(seconds))")
    }
}

/// Rounded-square avatar with initials (no circles next to the charts).
struct InitialsAvatar: View {
    let name: String?
    var color: Color = FlowTheme.accent
    var size: CGFloat = 20
    var body: some View {
        Text(InsightsStyle.initials(name))
            .font(.system(size: size * 0.42, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color, in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
    }
}

private struct SectionHeading<Trailing: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: 15, weight: .semibold))
            if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(FlowTheme.inkFaint) }
            Spacer()
            trailing()
        }
    }
}

extension SectionHeading where Trailing == EmptyView {
    init(title: String, detail: String? = nil) { self.init(title: title, detail: detail) { EmptyView() } }
}

// MARK: - Status banner

/// Where the AI summary stands for this meeting. The three unavailable messages use the agreed wording
/// and name the agent in use. Nothing shows once the summary is done.
struct AISummaryStatusBanner: View {
    let meetingID: UUID
    @ObservedObject var intelligence: MeetingIntelligence
    /// Offer to summarize when the meeting has a transcript but no AI summary and none is queued.
    var offerSummary = false

    var body: some View {
        if let state = intelligence.state(for: meetingID) {
            switch state.phase {
            case .queued, .running:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(state.phase == .running ? "\(intelligence.agentName) is writing the AI summary…" : "AI summary queued")
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(FlowTheme.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            case .waiting:
                waiting(state)
            case .failed:
                FlowBanner(symbol: "exclamationmark.circle.fill", tint: FlowTheme.warning, title: "The AI summary didn’t work this time.",
                           detail: state.lastError.map { UserNotice.summary($0) }) {
                    Button("Try again") { intelligence.enqueue(meetingID) }.buttonStyle(.flow(.secondary, size: .small))
                }
            case .done:
                EmptyView()
            }
        } else if offerSummary {
            FlowBanner(symbol: "sparkles", title: "No AI summary for this meeting yet",
                       detail: "\(intelligence.agentName) can write one: topics, decisions, action items and follow-ups.") {
                Button("Get AI summary") { intelligence.summarize(meetingID) }.buttonStyle(.flow(.primary, size: .small))
            }
        }
    }

    @ViewBuilder private func waiting(_ state: AISummaryState) -> some View {
        let availability = state.availability ?? .unreachable(detail: "")
        let message = intelligence.message(for: availability) ?? "AI summary queued"
        switch availability {
        case .notInstalled:
            FlowBanner(symbol: "exclamationmark.triangle.fill", tint: FlowTheme.warning, title: message,
                       detail: setupDetail ?? "This meeting is saved and will be summarized as soon as it’s set up.") {
                if intelligence.canInstallAgent {
                    if intelligence.agentSetup == .installing {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Set up") { intelligence.installAgent() }.buttonStyle(.flow(.primary, size: .small))
                    }
                } else {
                    Button("How to install") { NSWorkspace.shared.open(MeetingIntelligence.installHelpURL) }.buttonStyle(.flow(.ghost, size: .small))
                }
                Button("Check again") { intelligence.retryNow() }.buttonStyle(.flow(.secondary, size: .small))
                    .disabled(intelligence.agentSetup == .installing)
            }
        case .notSignedIn:
            FlowBanner(symbol: "exclamationmark.triangle.fill", tint: FlowTheme.warning, title: message,
                       detail: "Run claude in Terminal and sign in, then come back.") {
                Button("Check again") { intelligence.retryNow() }.buttonStyle(.flow(.secondary, size: .small))
            }
        case .unreachable, .ready:
            FlowBanner(symbol: "arrow.clockwise", tint: FlowTheme.warning, title: message, detail: retryDetail(state)) {
                Button { intelligence.retryNow() } label: { Label("Retry", systemImage: "arrow.clockwise") }
                    .buttonStyle(.flow(.primary, size: .small))
            }
        }
    }

    private var setupDetail: String? {
        switch intelligence.agentSetup {
        case .installing: return "Setting up \(intelligence.agentName)… this takes about a minute."
        case .failed(let message): return message
        case .idle: return nil
        }
    }

    private func retryDetail(_ state: AISummaryState) -> String? {
        let attempt = "attempt \(state.attempts) of \(RetryPolicy().maxAutomaticAttempts)"
        guard let next = state.nextAttempt else { return "Automatic retries paused · \(attempt)" }
        let wait = max(0, next.timeIntervalSinceNow)
        let text = wait < 90 ? "\(Int(wait.rounded())) s" : "\(Int((wait / 60).rounded())) min"
        return "Next try in \(text) · \(attempt)"
    }
}

// MARK: - Meeting insights

struct InsightsSummaryView: View {
    let record: MeetingRecord
    let insights: MeetingInsights
    @ObservedObject var intelligence: MeetingIntelligence
    @ObservedObject var playback: MeetingPlayback
    var openActions: () -> Void

    @State private var expandedEmail: Int? = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            overviewCard
            numbers
            tone
            if !insights.followUpEmails.isEmpty { drafts }
            footer
        }
    }

    private func play(_ seconds: Double) { Task { await playback.play(meetingID: record.id, from: seconds) } }

    // MARK: Overview

    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("TL;DR", systemImage: "sparkles").font(.system(size: 11.5, weight: .bold)).foregroundStyle(FlowTheme.accent)
                Spacer()
                Text([insights.generatedBy, insights.generatedAt.formatted(.relative(presentation: .named))].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint)
            }
            Text(insights.overview ?? insights.topics.prefix(2).map(\.summary).joined(separator: " "))
                .font(.system(size: 15)).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let quote = insights.keyQuote {
                HStack(alignment: .top, spacing: 10) {
                    Rectangle().fill(FlowTheme.accent.opacity(0.6)).frame(width: 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("“\(quote.text)”").font(.system(size: 13.5)).italic()
                        let detail = [quote.speaker, quote.translation.map { "“\($0)”" }].compactMap { $0 }.joined(separator: " · ")
                        if !detail.isEmpty { Text(detail).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted) }
                    }
                    Spacer()
                    if let at = quote.at { PlayChip(seconds: at) { play(at) } }
                }
                .padding(10)
                .background(FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
        .flowCard()
    }

    private var numbers: some View {
        let tickets = insights.actionItems.filter { intelligence.ticket(for: "\(record.id.uuidString)/\($0.id)") != nil }.count
        let carried = insights.actionItems.filter { $0.carriedOverFrom != nil }.count
        let logged = intelligence.decisionLogName
        let actionDetail = [tickets > 0 ? "\(tickets) ticket\(tickets == 1 ? "" : "s") created" : nil, carried > 0 ? "\(carried) carried over" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 12) {
            NumberTile(symbol: "flag", title: "Decisions", value: insights.decisions.count,
                       detail: logged.map { "Logged to \($0)" } ?? "Not logged", detailIsGood: logged != nil, action: openActions)
            NumberTile(symbol: "checklist", title: "Action items", value: insights.actionItems.count,
                       detail: !actionDetail.isEmpty ? actionDetail : insights.actionItems.isEmpty ? "None this meeting" : "No tickets yet",
                       action: openActions)
            NumberTile(symbol: "questionmark.circle", title: "Open questions", value: insights.openQuestions.count,
                       detail: !insights.parkingLot.isEmpty ? "\(insights.parkingLot.count) more in the parking lot"
                        : insights.openQuestions.isEmpty ? "None raised" : "To follow up", action: openActions)
        }
    }

    // MARK: Tone

    private var tone: some View {
        let duration = insights.timelineDuration(for: record)
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "Tone") { Text("Mood & moments").font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint) }
            VStack(alignment: .leading, spacing: 12) {
                Text(toneSummary).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                MoodStrip(topics: insights.topics, duration: duration).frame(height: 10)
                HStack {
                    Text("0:00"); Spacer(); Text("Mood across the meeting"); Spacer(); Text(InsightsStyle.stamp(duration))
                }.font(.system(size: 10.5)).foregroundStyle(FlowTheme.inkFaint)
                ForEach(Array(moments.prefix(4).enumerated()), id: \.offset) { _, moment in
                    HStack(spacing: 8) {
                        Image(systemName: moment.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(moment.color).frame(width: 18)
                        Text(moment.title).font(.system(size: 12.5, weight: .semibold))
                        Text(moment.topic).font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted).lineLimit(1)
                        Spacer()
                        PlayChip(seconds: moment.at) { play(moment.at) }
                    }
                }
            }
            .flowCard(padding: 16)
        }
    }

    private var toneSummary: String {
        guard !insights.topics.isEmpty else { return "No tone information." }
        var weights: [MeetingInsights.Topic.Sentiment: Double] = [:]
        for topic in insights.topics { weights[topic.sentiment, default: 0] += topic.end - topic.start }
        let dominant = weights.max { $0.value < $1.value }?.key ?? .neutral
        let tense = insights.topics.filter { $0.sentiment == .tense }.map(\.title)
        let lead: String
        switch dominant {
        case .agreement, .positive: lead = "Constructive overall."
        case .tense: lead = "Tense overall."
        case .mixed: lead = "Mixed overall."
        case .neutral: lead = "Calm and matter-of-fact."
        }
        return tense.isEmpty ? lead : "\(lead) Tension around \(ListFormatter.localizedString(byJoining: Array(tense.prefix(2))))."
    }

    private struct Moment { var symbol: String; var color: Color; var title: String; var topic: String; var at: Double }

    private var moments: [Moment] {
        insights.topics.flatMap { topic in
            topic.cues.compactMap { cue -> Moment? in
                switch cue.kind {
                case .tension: return Moment(symbol: "bolt.fill", color: FlowTheme.recording, title: "Tension", topic: topic.title, at: cue.at)
                case .agreement: return Moment(symbol: "checkmark", color: FlowTheme.success, title: "Agreement", topic: topic.title, at: cue.at)
                case .longSilence: return Moment(symbol: "clock", color: FlowTheme.inkMuted, title: "Long silence", topic: topic.title, at: cue.at)
                case .highEnergy: return Moment(symbol: "waveform", color: FlowTheme.accent, title: "High energy", topic: topic.title, at: cue.at)
                case .laughter: return Moment(symbol: "face.smiling", color: FlowTheme.success, title: "Laughter", topic: topic.title, at: cue.at)
                case .lowEnergy, .other: return nil
                }
            }
        }.sorted { $0.at < $1.at }
    }

    // MARK: Drafts

    private var drafts: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "Follow-up drafts", detail: "\(insights.followUpEmails.count) ready") {
                Text("Drafts only. OpenScribe never sends email for you.").font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint)
            }
            VStack(spacing: 0) {
                ForEach(Array(insights.followUpEmails.enumerated()), id: \.offset) { index, email in
                    if index > 0 { Rectangle().fill(FlowTheme.line).frame(height: 1) }
                    EmailDraftRow(email: email, topic: insights.topics.first { $0.id == email.topicId }?.title,
                                  addresses: addresses(for: email), expanded: expandedEmail == index) {
                        withAnimation(FlowTheme.spring) { expandedEmail = expandedEmail == index ? nil : index }
                    }
                }
            }
            .background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FlowTheme.line, lineWidth: 1))
        }
    }

    /// Email addresses for the draft's recipients, from the calendar invite when names match.
    private func addresses(for email: MeetingInsights.FollowUpEmail) -> [String] {
        let invitees = record.invitees ?? []
        return email.to.compactMap { recipient in
            if recipient.contains("@") { return recipient }
            let key = recipient.lowercased()
            return invitees.first { $0.name.lowercased() == key || $0.name.lowercased().hasPrefix(key + " ") }?.email
        }
    }

    private var footer: some View {
        HStack {
            Text("AI-generated. Check the linked audio before relying on a decision or action.")
                .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkFaint)
            Spacer()
            Button("Summarize again") { intelligence.summarize(record.id) }.buttonStyle(.flow(.ghost, size: .small))
        }
    }
}

private struct NumberTile: View {
    let symbol: String
    let title: String
    let value: Int
    var detail: String
    var detailIsGood = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(title, systemImage: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(FlowTheme.inkMuted)
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(FlowTheme.inkFaint)
                }
                Text("\(value)").font(.system(size: 26, weight: .semibold)).monospacedDigit().foregroundStyle(FlowTheme.ink)
                HStack(spacing: 4) {
                    if detailIsGood { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(FlowTheme.success) }
                    Text(detail.isEmpty ? " " : detail).font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(hovering ? FlowTheme.surfaceHover : FlowTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FlowTheme.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Timeline

private extension MeetingInsights {
    func timelineDuration(for record: MeetingRecord) -> Double {
        max(record.duration, topics.map(\.end).max() ?? 0, record.segments.map { $0.start + $0.duration }.max() ?? 0)
    }
}

/// The same topic selection and playback controls serve the short strip and the full timeline.
struct MeetingTimeline: View {
    let record: MeetingRecord
    let insights: MeetingInsights
    @ObservedObject var playback: MeetingPlayback
    let openActions: () -> Void
    let openDecisions: () -> Void
    @State private var selected: String?
    @State private var detailed = false

    private var duration: Double { insights.timelineDuration(for: record) }

    private func play(_ seconds: Double) { Task { await playback.play(meetingID: record.id, from: seconds) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Button { detailed.toggle() } label: {
                    HStack(spacing: 6) {
                        Text("Timeline").font(.system(size: 15, weight: .semibold))
                        Image(systemName: detailed ? "chevron.up" : "chevron.down").font(.system(size: 10, weight: .semibold))
                    }
                }.buttonStyle(.plain).help(detailed ? "Show topics only" : "Show energy, moments and sentiment")
                Spacer(minLength: 4)
                Button(action: openActions) {
                    Label("Actions \(insights.actionItems.count)", systemImage: "checklist")
                }.buttonStyle(.flow(.ghost, size: .small))
                Button(action: openDecisions) {
                    Label("Decisions \(insights.decisions.count)", systemImage: "flag")
                }.buttonStyle(.flow(.ghost, size: .small))
            }
            VStack(spacing: 0) {
                TopicTimeline(insights: insights, duration: duration, selected: $selected,
                              playhead: playback.meetingID == record.id ? playback.position : nil,
                              onPlay: play, detailed: detailed)
                    .padding(.vertical, detailed ? 12 : 0)
                if let topic = insights.topics.first(where: { $0.id == selected }) {
                    Divider()
                    TopicDetail(topic: topic, insights: insights, onPlay: play)
                        .padding(14).background(FlowTheme.accentSoft.opacity(0.5))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(detailed || selected != nil ? FlowTheme.line : .clear))
        }
    }
}

/// The topic band: flat, horizontal, scrolls sideways for long meetings. Lanes: topics (with a sentiment
/// underline), energy, moments (decisions, actions, questions, cues), then a full-width overview strip.
struct TopicTimeline: View {
    let insights: MeetingInsights
    let duration: Double
    @Binding var selected: String?
    var playhead: Double?
    var onPlay: (Double) -> Void

    var detailed = true
    @State private var compactWidth: CGFloat = 0
    private let laneLabelWidth: CGFloat = 70
    /// About 60 points per 5 minutes reads well; short meetings stretch to fill the width instead.
    private func scale(for width: CGFloat) -> CGFloat {
        guard duration > 0 else { return 1 }
        return max(width / CGFloat(duration), 0.2)
    }

    @ViewBuilder var body: some View {
        if detailed {
            fullTimeline
        } else {
            let count = CGFloat(max(1, insights.topics.count))
            let width = max(120, (compactWidth - 6 * (count - 1)) / count)
            // Narrow cards wrap the title onto a second line instead of cutting it to a few words.
            let lines = width < 230 ? 2 : 1
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(insights.topics) { topic in
                        topicButton(topic, width: width, lines: lines)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: lines == 2 ? 70 : 56)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { compactWidth = $0 }
        }
    }

    private var fullTimeline: some View {
        GeometryReader { geometry in
            let visible = max(1, geometry.size.width - laneLabelWidth - 30)
            let perSecond = max(scale(for: visible), duration > 2700 ? 0.22 : 0)
            let content = CGFloat(duration) * perSecond
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: 18)
                        lane("TOPICS").frame(height: 52)
                        lane("ENERGY").frame(height: 34)
                        lane("MOMENTS").frame(height: 26)
                    }
                    .frame(width: laneLabelWidth)
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: true) {
                            ZStack(alignment: .topLeading) {
                                VStack(alignment: .leading, spacing: 0) {
                                    ruler(perSecond: perSecond, width: content).frame(height: 18)
                                    topicLane(perSecond: perSecond).frame(width: content, height: 52, alignment: .leading)
                                    energyLane(perSecond: perSecond).frame(width: content, height: 34, alignment: .leading)
                                    momentsLane(perSecond: perSecond).frame(width: content, height: 26, alignment: .leading)
                                }
                                if let playhead {
                                    Rectangle().fill(FlowTheme.accent).frame(width: 2, height: 130)
                                        .offset(x: CGFloat(playhead) * perSecond)
                                        .id("playhead")
                                }
                            }
                            .frame(width: content, alignment: .leading)
                            .padding(.trailing, 16)
                        }
                        .onChange(of: selected) { _, id in if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } } }
                    }
                }
                HStack(spacing: 0) {
                    lane("OVERVIEW").frame(width: laneLabelWidth)
                    MoodStrip(topics: insights.topics, duration: duration, selected: selected).frame(height: 10).padding(.trailing, 16)
                }
                legend.padding(.leading, laneLabelWidth)
            }
            .padding(.leading, 14)
        }
        .frame(height: 196)
    }

    private func lane(_ title: String) -> some View {
        Text(title).font(.system(size: 9.5, weight: .bold)).tracking(0.6).foregroundStyle(FlowTheme.inkFaint)
            .frame(maxHeight: .infinity, alignment: .center)
    }

    private func ruler(perSecond: CGFloat, width: CGFloat) -> some View {
        let step: Double = duration > 3600 ? 600 : duration > 1200 ? 300 : duration > 300 ? 60 : 15
        let marks = stride(from: step, to: duration, by: step).map { $0 }
        return ZStack(alignment: .topLeading) {
            ForEach(marks, id: \.self) { mark in
                Text(InsightsStyle.stamp(mark)).font(.system(size: 10)).monospacedDigit().foregroundStyle(FlowTheme.inkFaint)
                    .fixedSize().offset(x: CGFloat(mark) * perSecond - 14)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private func topicLane(perSecond: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(insights.topics) { topic in
                topicButton(topic, width: max(CGFloat(topic.end - topic.start) * perSecond - 4, 6))
                .offset(x: CGFloat(topic.start) * perSecond + 2)
                .id(topic.id)
            }
        }
    }

    private func topicButton(_ topic: MeetingInsights.Topic, width: CGFloat, lines: Int = 1) -> some View {
        let playing = playhead.map { $0 >= topic.start && $0 < topic.end } ?? false
        let isSelected = topic.id == selected
        return Button { selected = isSelected ? nil : topic.id } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(topic.title).font(.system(size: 12, weight: .semibold)).lineLimit(lines)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(InsightsStyle.stamp(topic.start)) – \(InsightsStyle.stamp(topic.end))").lineLimit(1)
                    .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(FlowTheme.inkMuted)
                Spacer(minLength: 0)
                Capsule().fill(InsightsStyle.sentimentColor(topic.sentiment)).frame(height: 3)
            }
            .foregroundStyle(FlowTheme.ink)
            .padding(.horizontal, 9).padding(.top, 7).padding(.bottom, 6)
            .frame(width: width, height: lines == 2 ? 64 : 50, alignment: .leading)
            .background(isSelected || playing ? FlowTheme.accentSoft : FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(isSelected ? FlowTheme.accent : FlowTheme.line, lineWidth: isSelected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clipped()
        .help("\(topic.title) · Select topic at \(InsightsStyle.stamp(topic.start))")
        .contextMenu { Button("Play from \(InsightsStyle.stamp(topic.start))") { onPlay(topic.start) } }
    }

    /// One bar per topic; height follows the topic's energy (measured cues inform it).
    private func energyLane(perSecond: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            ForEach(insights.topics) { topic in
                let height: CGFloat = topic.energy == .high ? 26 : topic.energy == .medium ? 16 : 7
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(FlowTheme.accent.opacity(topic.energy == .high ? 0.75 : topic.energy == .medium ? 0.45 : 0.25))
                    .frame(width: max(CGFloat(topic.end - topic.start) * perSecond - 4, 4), height: height)
                    .offset(x: CGFloat(topic.start) * perSecond + 2)
            }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 4)
    }

    private struct Marker: Identifiable { let id: String; let at: Double; let symbol: String; let color: Color; let help: String }

    private var markers: [Marker] {
        var result: [Marker] = []
        for decision in insights.decisions { if let at = decision.at { result.append(Marker(id: "d" + decision.id, at: at, symbol: "flag.fill", color: FlowTheme.accent, help: decision.text)) } }
        for item in insights.actionItems { if let at = item.at { result.append(Marker(id: "a" + item.id, at: at, symbol: "checkmark", color: FlowTheme.success, help: item.text)) } }
        for question in insights.openQuestions { if let at = question.at { result.append(Marker(id: "q" + question.id, at: at, symbol: "questionmark", color: Color(red: 0.27, green: 0.47, blue: 0.70), help: question.text)) } }
        for topic in insights.topics {
            for (index, cue) in topic.cues.enumerated() where cue.kind == .tension {
                result.append(Marker(id: "c\(topic.id)-\(index)", at: cue.at, symbol: "bolt.fill", color: FlowTheme.recording, help: cue.note))
            }
        }
        return result
    }

    private func momentsLane(perSecond: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            ForEach(markers) { marker in
                Button { onPlay(marker.at) } label: {
                    Image(systemName: marker.symbol).font(.system(size: 9, weight: .bold)).foregroundStyle(marker.color)
                        .frame(width: 20, height: 20)
                        .background(marker.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("\(marker.help) · Play from \(InsightsStyle.stamp(marker.at))")
                .offset(x: CGFloat(marker.at) * perSecond - 10)
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 12) {
            ForEach([MeetingInsights.Topic.Sentiment.agreement, .positive, .mixed, .neutral, .tense], id: \.self) { sentiment in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(InsightsStyle.sentimentColor(sentiment)).frame(width: 8, height: 8)
                    Text(InsightsStyle.sentimentLabel(sentiment))
                }
            }
            Spacer()
        }
        .font(.system(size: 10.5)).foregroundStyle(FlowTheme.inkMuted)
    }
}

/// Topics as proportional colour segments across the whole meeting (no scrolling).
struct MoodStrip: View {
    let topics: [MeetingInsights.Topic]
    let duration: Double
    var selected: String?

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 2) {
                ForEach(topics) { topic in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(InsightsStyle.sentimentColor(topic.sentiment).opacity(selected == nil || selected == topic.id ? 1 : 0.55))
                        .frame(width: max(2, geometry.size.width * CGFloat((topic.end - topic.start) / max(duration, 1)) - 2))
                }
            }
        }
    }
}

private struct TopicDetail: View {
    let topic: MeetingInsights.Topic
    let insights: MeetingInsights
    let onPlay: (Double) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(InsightsStyle.sentimentColor(topic.sentiment)).frame(width: 8, height: 8)
                Text(topic.title).font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { onPlay(topic.start) } label: { Label("Play from \(InsightsStyle.stamp(topic.start))", systemImage: "play.fill") }
                    .buttonStyle(.flow(.primary, size: .small))
            }
            HStack(spacing: 8) {
                Text("\(InsightsStyle.stamp(topic.start)) – \(InsightsStyle.stamp(topic.end))")
                    .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(FlowTheme.inkMuted)
                FlowBadge(text: InsightsStyle.sentimentLabel(topic.sentiment), color: InsightsStyle.sentimentColor(topic.sentiment), symbol: "circle.fill")
                FlowBadge(text: "\(topic.energy.rawValue.capitalized) energy", color: FlowTheme.inkMuted, symbol: "waveform")
            }
            Text(topic.summary).font(.system(size: 13)).foregroundStyle(FlowTheme.ink).lineSpacing(2)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            let items = rows
            if !items.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Rectangle().fill(FlowTheme.line).frame(height: 1) }
                        HStack(spacing: 10) {
                            Image(systemName: row.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(row.color).frame(width: 18)
                            Text(row.text).font(.system(size: 12.5)).lineLimit(2)
                            Spacer()
                            if let due = row.due { Text(due).font(.system(size: 11, weight: .medium)).foregroundStyle(FlowTheme.inkMuted) }
                            if let at = row.at { PlayChip(seconds: at) { onPlay(at) } }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                }
                .background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FlowTheme.line, lineWidth: 1))
            }
        }
    }

    private struct Row { var symbol: String; var color: Color; var text: String; var due: String?; var at: Double? }

    private var rows: [Row] {
        insights.decisions.filter { $0.topicId == topic.id }.map { Row(symbol: "flag.fill", color: FlowTheme.accent, text: $0.text, at: $0.at) }
        + insights.actionItems.filter { $0.topicId == topic.id }.map {
            Row(symbol: "checkmark", color: FlowTheme.success, text: [$0.owner, $0.text].compactMap { $0 }.joined(separator: ": "),
                due: $0.due.flatMap(DueDate.short) ?? $0.dueText, at: $0.at)
        }
        + insights.openQuestions.filter { $0.topicId == topic.id }.map {
            Row(symbol: "questionmark.circle", color: Color(red: 0.27, green: 0.47, blue: 0.70), text: $0.text, due: "Open", at: $0.at)
        }
    }
}

enum DueDate {
    /// "2026-12-09" → "Wed 9 Dec".
    static func short(_ iso: String) -> String? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: iso) else { return nil }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }
}

/// Share is of all speech, including simultaneous voices. A track may contain several people.
struct MeetingParticipation {
    let rows: [MeetingInsights.TalkTime]
    let estimated: Bool
    let userID: String?

    init(record: MeetingRecord, insights: MeetingInsights?) {
        let saved = insights?.talkTime.filter { $0.seconds.isFinite && $0.seconds > 0 } ?? []
        if !saved.isEmpty {
            let bySource = insights?.talkTimeIsEstimated == true
            estimated = bySource
            rows = saved.map { entry in
                guard bySource else { return entry }
                // The no-diarization path uses M1 and S1 for whole tracks. Preserve saved names.
                let source = entry.speakerId.hasPrefix("M") ? record.microphoneLabel : record.systemLabel
                var row = entry
                row.name = entry.name.map { $0 == source ? source : "\($0) · \(source)" } ?? source
                return row
            }.sorted { $0.seconds == $1.seconds ? $0.speakerId < $1.speakerId : $0.seconds > $1.seconds }
            // Match the primary microphone voice even when someone else spoke for longer.
            userID = bySource ? nil : rows.first { $0.speakerId.hasPrefix("M") }?.speakerId
        } else {
            let entries = record.segments.compactMap { segment -> InsightsTranscript.Entry? in
                guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return .init(id: segment.id, start: segment.start, end: segment.start + segment.duration,
                             track: segment.track, text: segment.text)
            }
            rows = TalkTimeCalculator.compute(.init(entries: entries, duration: record.duration),
                                              names: ["microphone": record.microphoneLabel, "system": record.systemLabel])
            estimated = true
            userID = nil
        }
    }

    var leader: String? {
        guard !estimated, rows.count > 1, rows[0].seconds.rounded() > rows[1].seconds.rounded() else { return nil }
        return rows[0].speakerId
    }

    func label(_ entry: MeetingInsights.TalkTime) -> String {
        let name = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty { return name }
        return entry.speakerId == userID ? "You" : "Speaker \(entry.speakerId)"
    }
}

struct MeetingTalkTime: View {
    let record: MeetingRecord
    let insights: MeetingInsights?
    let narrow: Bool
    let onName: (String, String) -> Void
    @State private var showAll = false

    var body: some View {
        let data = MeetingParticipation(record: record, insights: insights)
        let count = data.rows.count
        if count > 0 {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(title: "Talk time", detail: data.estimated ? "Estimated by audio source"
                               : count == 1 ? "1 speaker" : "\(count) speakers") {
                    if count > 3 {
                        Button(showAll ? "Show fewer" : "Show all \(count)") { showAll.toggle() }
                            .font(.system(size: 12, weight: .medium)).buttonStyle(.plain).foregroundStyle(FlowTheme.accent)
                    }
                }
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(data.rows.prefix(showAll ? count : 3).enumerated()), id: \.element.speakerId) { index, entry in
                        TalkTimeRow(entry: entry, label: data.label(entry),
                                    color: InsightsStyle.speakerPalette[index % InsightsStyle.speakerPalette.count],
                                    isUser: entry.speakerId == data.userID, leading: entry.speakerId == data.leader,
                                    narrow: narrow, canName: !data.estimated) { name in
                            onName(entry.speakerId, name)
                        }
                    }
                    if data.estimated {
                        Text("Based on transcript sections. A source can include several people or pauses.")
                            .font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted)
                    }
                }
                .flowCard(padding: 12)
            }
            .onChange(of: record.id) { _, _ in showAll = false }
        }
        if let insights, let invitees = record.invitees, !invitees.isEmpty {
            let missing = AttendanceMatcher.noShows(insights.attendees, invitees: invitees).map(\.name)
            let joined = invitees.count - missing.count
            let absent = missing.isEmpty ? "" : " \(ListFormatter.localizedString(byJoining: missing)) didn’t."
            Label("\(joined) of \(invitees.count) invitees joined.\(absent)", systemImage: "checkmark")
                .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
        }
    }
}

private struct TalkTimeRow: View {
    let entry: MeetingInsights.TalkTime
    let label: String
    let color: Color
    let isUser: Bool
    let leading: Bool
    let narrow: Bool
    let canName: Bool
    let onName: (String) -> Void
    @State private var naming = false
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    InitialsAvatar(name: label, color: color, size: 20)
                    Text(label).font(.system(size: 13, weight: leading ? .semibold : .regular))
                        .lineLimit(1).help(label)
                    if isUser && label != "You" {
                        Text("(you)").font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted).fixedSize()
                    }
                    if canName {
                        Button {
                            draft = entry.name ?? ""
                            naming = true
                        } label: {
                            Image(systemName: "pencil").font(.system(size: 12)).frame(width: 18, height: 20)
                        }
                        .buttonStyle(.plain).foregroundStyle(FlowTheme.inkMuted)
                        .help("Name this voice").accessibilityLabel("Rename \(label)")
                        .popover(isPresented: $naming) { namePopover }
                    }
                }
                .frame(width: narrow ? nil : 186, alignment: .leading)
                if narrow { Spacer(minLength: 0) } else { bar }
                Text(FlowFormat.duration(entry.seconds)).font(.system(size: 12)).monospacedDigit()
                    .foregroundStyle(FlowTheme.inkMuted).frame(width: 58, alignment: .trailing)
                Text(entry.share < 0.005 ? "<1%" : entry.share.formatted(.percent.precision(.fractionLength(0))))
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(leading ? FlowTheme.accent : FlowTheme.ink)
                    .frame(width: 42, alignment: .trailing)
            }
            if narrow { bar }
        }
        .contextMenu {
            if canName { Button("Name this voice…") { draft = entry.name ?? ""; naming = true } }
        }
    }

    private var bar: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(FlowTheme.surfaceMuted)
                Capsule().fill(color).frame(width: max(2, geometry.size.width * entry.share))
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    private var namePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Who is this voice?").font(.system(size: 13, weight: .semibold))
            TextField("Name", text: $draft).flowField().frame(width: 220).onSubmit(save)
            Text("This name is saved for this meeting. Enable Remember voices to recognize this speaker in future meetings.")
                .font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted).frame(width: 220, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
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

private struct EmailDraftRow: View {
    let email: MeetingInsights.FollowUpEmail
    let topic: String?
    let addresses: [String]
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "envelope").font(.system(size: 12)).foregroundStyle(FlowTheme.accent)
                    .frame(width: 26, height: 26).background(FlowTheme.accentSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(email.subject).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if let topic { FlowBadge(text: topic, color: FlowTheme.inkMuted, symbol: "number") }
                    }
                    Text("To \(ListFormatter.localizedString(byJoining: email.to))").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                }
                Spacer()
                if expanded {
                    Button { FlowFormat.copy("Subject: \(email.subject)\n\n\(email.body)") } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .buttonStyle(.flow(.secondary, size: .small))
                    Button { openInMail() } label: { Label("Open in Mail", systemImage: "envelope") }
                        .buttonStyle(.flow(.secondary, size: .small))
                } else {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(FlowTheme.inkFaint)
                }
            }
            if expanded {
                Text(email.body).font(.system(size: 12.5)).foregroundStyle(FlowTheme.ink).lineSpacing(2)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.leading, 36)
            }
        }
        .padding(14)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
    }

    /// Opens a draft in the default mail app. Nothing is sent.
    private func openInMail() {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = addresses.joined(separator: ",")
        components.queryItems = [URLQueryItem(name: "subject", value: email.subject), URLQueryItem(name: "body", value: email.body)]
        if let url = components.url { NSWorkspace.shared.open(url) }
    }
}

// MARK: - Player bar

/// Pinned at the bottom of a meeting while its audio is loaded.
struct MeetingPlayerBar: View {
    @ObservedObject var playback: MeetingPlayback
    let insights: MeetingInsights?

    var body: some View {
        HStack(spacing: 12) {
            FlowIconButton(symbol: "gobackward.15", help: "Back 15 seconds") { playback.skip(-15) }
            Button { playback.toggle() } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 12, weight: .bold))
                    .foregroundStyle(FlowTheme.primaryText).frame(width: 30, height: 30)
                    .background(FlowTheme.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain).help(playback.isPlaying ? "Pause" : "Play")
            FlowIconButton(symbol: "goforward.15", help: "Forward 15 seconds") { playback.skip(15) }
            Text(InsightsStyle.stamp(playback.position)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(FlowTheme.surfaceMuted)
                    Capsule().fill(FlowTheme.accent).frame(width: geometry.size.width * CGFloat(playback.position / max(playback.duration, 1)))
                }
                .contentShape(Rectangle())
                .onTapGesture { location in playback.seek(to: Double(location.x / max(geometry.size.width, 1)) * playback.duration) }
            }
            .frame(height: 5)
            Text(InsightsStyle.stamp(playback.duration)).font(.system(size: 12)).monospacedDigit().foregroundStyle(FlowTheme.inkFaint)
            if let topic = insights?.topics.first(where: { playback.position >= $0.start && playback.position < $0.end }) {
                FlowBadge(text: topic.title, color: InsightsStyle.sentimentColor(topic.sentiment)).lineLimit(1).frame(maxWidth: 140)
            }
            FlowIconButton(symbol: "xmark", help: "Close player") { playback.stop() }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(FlowTheme.surface)
        .overlay(alignment: .top) { Rectangle().fill(FlowTheme.line).frame(height: 1) }
        .alert("Can’t play this meeting", isPresented: Binding(get: { playback.error != nil }, set: { if !$0 { playback.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(playback.error ?? "") }
    }
}
