import AppKit
import OpenScribeContext
import OpenScribeInsights
import SwiftUI

// Pieces of the meeting page that don't depend on the summary's layout: shared bits, the status banner,
// who took part, follow-up drafts and the player.

// MARK: - Shared bits

enum InsightsStyle {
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

struct SectionHeading<Trailing: View>: View {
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
    /// Names the agent suggested, by voice. They count as names only once the user accepts them.
    let guesses: [String: String]
    /// Version 2 text calls an unnamed voice "Speaker 2", so its row does too.
    private let labels: [String: String]

    init(record: MeetingRecord, insights: MeetingInsights?) {
        guesses = Dictionary((insights?.guesses ?? []).compactMap { guess in guess.name.map { (guess.speakerId, $0) } }, uniquingKeysWith: { first, _ in first })
        labels = (insights?.schemaVersion ?? 1) < 2 ? [:] : SpeakerText.labels(insights?.talkTime.map { ($0.speakerId, $0.name) } ?? [])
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
            // From version 2 on, several people sharing the microphone means nobody is assumed to be the user.
            let microphones = rows.filter { $0.speakerId.hasPrefix("M") }
            userID = bySource || (insights?.schemaVersion ?? 1) >= 2 && microphones.count > 1 ? nil : microphones.first?.speakerId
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
        if let label = labels[entry.speakerId] { return label }
        return entry.speakerId == userID ? "You" : "Speaker \(entry.speakerId)"
    }
}

// MARK: - Follow-up drafts

struct FollowUpDrafts: View {
    let record: MeetingRecord
    let insights: MeetingInsights
    @State private var expandedEmail: Int?

    var body: some View {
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
            .listCard()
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
    let outline: MeetingOutline?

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
            if let topic = outline?.topics.first(where: { playback.position >= $0.start && playback.position < $0.end }) {
                FlowBadge(text: topic.title, color: outline?.section(of: topic)?.color ?? FlowTheme.inkMuted).lineLimit(1).frame(maxWidth: 140)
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
