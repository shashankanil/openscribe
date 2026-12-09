import Combine
import SwiftUI

/// Keeps `ActivityStats` current without recomputing on every redraw: every workspace page stays mounted,
/// and the controller publishes often while recording.
@MainActor
final class StatsModel: ObservableObject {
    @Published private(set) var stats = ActivityStats(events: [])
    private var subscription: AnyCancellable?
    private var notes: [VoiceNote] = []
    private var meetings: [MeetingRecord] = []
    private var generation = 0

    init(store: AppStore, meetingStore: MeetingStore) {
        notes = store.notes
        meetings = meetingStore.meetings
        subscription = store.$notes.combineLatest(meetingStore.$meetings)
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] notes, meetings in
                self?.notes = notes
                self?.meetings = meetings
                self?.refresh()
            }
        refresh()
    }

    /// Recomputes off the main thread. Also called when the page appears, so the streak follows the date.
    func refresh() {
        generation += 1
        let generation = generation, notes = notes, meetings = meetings
        Task.detached(priority: .utility) {
            let stats = ActivityStats(events: ActivityEvent.events(notes: notes, meetings: meetings))
            await MainActor.run { [weak self] in
                guard let self, self.generation == generation else { return }
                self.stats = stats
            }
        }
    }
}

struct StatsView: View {
    @ObservedObject var controller: AppController
    @StateObject private var model: StatsModel

    init(controller: AppController) {
        self.controller = controller
        _model = StateObject(wrappedValue: StatsModel(store: controller.store, meetingStore: controller.meetings.store))
    }

    var body: some View {
        StatsContent(stats: model.stats)
            .onAppear { model.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in model.refresh() }
    }

    static func number(_ value: Int) -> String { value.formatted(.number) }
    static func minutes(_ value: Int) -> String { "\(number(value)) \(value == 1 ? "minute" : "minutes")" }
    static func days(_ value: Int) -> String { "\(value) \(value == 1 ? "day" : "days")" }
    static func shortDate(_ date: Date) -> String { date.formatted(.dateTime.month(.abbreviated).day()) }
    static func hours(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let hours = Double(minutes) / 60
        return hours < 10 ? String(format: "%.1f h", hours) : "\(Int(hours.rounded())) h"
    }
}

/// The Stats page for a given set of numbers. Separate from `StatsView` so it renders without an app controller.
struct StatsContent: View {
    let stats: ActivityStats

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowLayout.sectionSpacing) {
                FlowPageHeader(title: "Stats", subtitle: "Your dictation and meetings, day by day.") { streakPill }
                tiles
                FlowSettingsGroup(title: "Activity", footer: calendarFooter) {
                    ActivityCalendar(stats: stats).padding(16)
                }
                badges
                if !stats.topApps.isEmpty { topApps }
            }
            .flowPageBody(maxWidth: FlowLayout.wideWidth, top: 28)
        }
    }

    // MARK: Header

    private var streakPill: some View {
        let streak = stats.currentStreak
        return HStack(spacing: 6) {
            Image(systemName: streak > 0 ? "flame.fill" : "flame")
                .foregroundStyle(streak > 0 ? FlowTheme.accent : FlowTheme.inkFaint)
            Text(streak > 0 ? "\(streak)-day streak" : "No streak yet").font(.system(size: 13, weight: .semibold))
            if streak > 0 && !stats.isActiveToday {
                Text("· dictate today to keep it").font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(streak > 0 ? FlowTheme.accentSoft : FlowTheme.surfaceMuted, in: Capsule())
    }

    // MARK: Tiles

    private var tiles: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12)], spacing: 12) {
            StatTile(symbol: "flame.fill", title: "Current streak", value: StatsView.days(stats.currentStreak),
                     detail: "Longest \(StatsView.days(stats.longestStreak))", highlighted: stats.currentStreak > 0)
            StatTile(symbol: "calendar", title: "Active days", value: StatsView.number(stats.activeDays),
                     detail: stats.bestDay.map { "Best day \(StatsView.shortDate($0.date))" } ?? "Dictate or record to start")
            StatTile(symbol: "text.word.spacing", title: "Words dictated", value: StatsView.number(stats.dictatedWords),
                     detail: "\(StatsView.number(stats.dictations)) dictations")
            StatTile(symbol: "hourglass", title: "Time saved typing", value: StatsView.hours(stats.timeSavedSeconds),
                     detail: "vs. typing at \(Int(ActivityStats.typingWordsPerMinute)) wpm", highlighted: stats.timeSavedSeconds >= 3600)
            StatTile(symbol: "person.2.wave.2", title: "Meetings", value: StatsView.number(stats.meetings),
                     detail: stats.meetings == 0 ? "None recorded yet" : "Longest \(StatsView.hours(stats.longestMeetingSeconds))")
            StatTile(symbol: "clock", title: "Meeting time", value: StatsView.hours(stats.meetingSeconds),
                     detail: StatsView.minutes(Int(stats.meetingSeconds / 60)))
            StatTile(symbol: "mouth", title: "Words spoken", value: StatsView.number(stats.spokenWords),
                     detail: "Includes your side of meetings")
            StatTile(symbol: "waveform", title: "Time dictating", value: StatsView.hours(stats.dictationSeconds),
                     detail: stats.dictations == 0 ? "—" : "\(StatsView.number(Int(Double(stats.dictatedWords) / max(1, stats.dictationSeconds / 60)))) words a minute")
        }
    }

    private var calendarFooter: String {
        let count = stats.activeDays
        return count == 0 ? "Each square is a day. Dictate or record a meeting to fill it in."
            : "Each square is a day, shaded by the words you dictated plus meeting time. \(count) active \(count == 1 ? "day" : "days") so far."
    }

    // MARK: Badges

    private var badges: some View {
        let all = stats.badges
        let earned = all.filter(\.earned).count
        return VStack(alignment: .leading, spacing: 8) {
            FlowSectionHeader("Badges", detail: "\(earned) of \(all.count)")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                ForEach(all.sorted { ($0.earned ? 0 : 1, -$0.progress) < ($1.earned ? 0 : 1, -$1.progress) }) { BadgeCard(badge: $0) }
            }
        }
    }

    // MARK: Apps

    private var topApps: some View {
        let apps = stats.topApps
        let top = Double(apps.first?.words ?? 1)
        return FlowSettingsGroup(title: "Where you dictate") {
            ForEach(Array(apps.enumerated()), id: \.offset) { index, app in
                if index > 0 { FlowRowDivider() }
                HStack(spacing: 12) {
                    Text(app.name).font(.system(size: 13, weight: .medium)).frame(width: 160, alignment: .leading).lineLimit(1)
                    GeometryReader { proxy in
                        Capsule().fill(FlowTheme.accent.opacity(0.75))
                            .frame(width: max(4, proxy.size.width * Double(app.words) / top), height: 6)
                            .frame(maxHeight: .infinity)
                    }
                    .frame(height: 14)
                    Text("\(StatsView.number(app.words)) words").font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(FlowTheme.inkMuted).frame(width: 96, alignment: .trailing)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
    }

}

private struct StatTile: View {
    let symbol: String
    let title: String
    let value: String
    let detail: String
    var highlighted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.system(size: 12, weight: .medium))
                .foregroundStyle(highlighted ? FlowTheme.accent : FlowTheme.inkMuted)
            Text(value).font(.system(size: 26, weight: .bold).monospacedDigit()).foregroundStyle(FlowTheme.ink)
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(detail).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted).lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(highlighted ? FlowTheme.accentSoft : FlowTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FlowTheme.line, lineWidth: 1))
    }
}

private struct BadgeCard: View {
    let badge: ActivityStats.Badge

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().fill(badge.earned ? FlowTheme.accent : FlowTheme.surfaceMuted).frame(width: 46, height: 46)
                if !badge.earned && badge.progress > 0 {
                    Circle().trim(from: 0, to: badge.progress)
                        .stroke(FlowTheme.accent.opacity(0.8), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90)).frame(width: 46, height: 46)
                }
                Image(systemName: badge.symbol).font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(badge.earned ? FlowTheme.primaryText : FlowTheme.inkFaint)
            }
            Text(badge.title).font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(badge.earned ? FlowTheme.ink : FlowTheme.inkMuted)
            Text(badge.earned ? badge.detail : "\(badge.detail) · \(Int((badge.progress * 100).rounded(.down)))%")
                .font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted)
                .multilineTextAlignment(.center).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10).padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .top)
        .background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(badge.earned ? FlowTheme.accent.opacity(0.45) : FlowTheme.line, lineWidth: 1))
        .opacity(badge.earned ? 1 : 0.85)
        .help(badge.earned ? "Earned: \(badge.detail)" : badge.detail)
    }
}

/// A year of days as a GitHub-style grid: one column per week, newest on the right.
struct ActivityCalendar: View {
    let stats: ActivityStats
    private let gap: CGFloat = 3
    private static let labelWidth: CGFloat = 24
    /// Width available to the grid, so the squares grow to fill the card.
    @State private var width: CGFloat = 0

    /// The square size that fits every week across the available width, within readable bounds.
    private func cell(weeks: Int) -> CGFloat {
        guard width > 0, weeks > 0 else { return 11 }
        // Leave room at the end for the last month's label, which can run past its column.
        let available = width - Self.labelWidth - 6 - gap * CGFloat(weeks - 1) - 14
        return min(16, max(10, available / CGFloat(weeks)))
    }

    var body: some View {
        let weeks = stats.weeks()
        let cell = cell(weeks: weeks.count)
        VStack(alignment: .leading, spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 6) {
                        weekdayLabels(cell: cell)
                        VStack(alignment: .leading, spacing: 4) {
                            monthLabels(weeks, cell: cell)
                            HStack(alignment: .top, spacing: gap) {
                                ForEach(Array(weeks.enumerated()), id: \.offset) { index, week in
                                    VStack(spacing: gap) {
                                        ForEach(0..<7, id: \.self) { row in square(week[row], cell: cell) }
                                    }
                                    .id(index)
                                }
                            }
                        }
                    }
                }
                .onAppear { proxy.scrollTo(weeks.count - 1, anchor: .trailing) }
            }
            HStack(spacing: 4) {
                Spacer()
                Text("Less").font(.system(size: 10.5)).foregroundStyle(FlowTheme.inkMuted)
                ForEach(0..<5, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(Self.color(level)).frame(width: 11, height: 11)
                }
                Text("More").font(.system(size: 10.5)).foregroundStyle(FlowTheme.inkMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    @ViewBuilder private func square(_ date: Date?, cell: CGFloat) -> some View {
        if let date {
            let level = stats.level(for: date)
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(Self.color(level))
                .overlay(RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .stroke(FlowTheme.ink.opacity(stats.calendar.isDate(date, inSameDayAs: stats.today) ? 0.55 : 0), lineWidth: 1))
                .frame(width: cell, height: cell)
                .help(tooltip(date))
        } else {
            Color.clear.frame(width: cell, height: cell)
        }
    }

    private func weekdayLabels(cell: CGFloat) -> some View {
        let symbols = stats.calendar.shortWeekdaySymbols
        return VStack(alignment: .trailing, spacing: gap) {
            Color.clear.frame(height: 14)
            ForEach(0..<7, id: \.self) { row in
                let index = (row + stats.calendar.firstWeekday - 1) % 7
                Text(row % 2 == 1 ? symbols[index] : "").font(.system(size: 9.5)).foregroundStyle(FlowTheme.inkMuted)
                    .frame(height: cell)
            }
        }
        .frame(width: Self.labelWidth, alignment: .trailing)
    }

    private func monthLabels(_ weeks: [[Date?]], cell: CGFloat) -> some View {
        HStack(alignment: .top, spacing: gap) {
            ForEach(Array(weeks.enumerated()), id: \.offset) { index, week in
                let first = week.compactMap { $0 }.first
                let label: String = {
                    guard let first, index > 0 else { return "" }
                    let previous = weeks[index - 1].compactMap { $0 }.first
                    guard let previous, stats.calendar.component(.month, from: previous) != stats.calendar.component(.month, from: first) else { return "" }
                    return first.formatted(.dateTime.month(.abbreviated))
                }()
                Text(label).font(.system(size: 9.5)).foregroundStyle(FlowTheme.inkMuted)
                    .fixedSize().frame(width: cell, height: 14, alignment: .leading)
            }
        }
    }

    private func tooltip(_ date: Date) -> String {
        let title = date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().year())
        guard let day = stats.day(date), day.isActive else { return "\(title): no activity" }
        var parts: [String] = []
        if day.dictations > 0 {
            parts.append("\(day.dictatedWords.formatted()) words in \(day.dictations) \(day.dictations == 1 ? "dictation" : "dictations")")
        }
        if day.meetings > 0 {
            parts.append("\(day.meetings) \(day.meetings == 1 ? "meeting" : "meetings"), \(StatsView.hours(day.meetingSeconds))")
        }
        return "\(title): " + parts.joined(separator: " · ")
    }

    static func color(_ level: Int) -> Color {
        switch level {
        case 0: return FlowTheme.surfaceMuted
        case 1: return FlowTheme.accent.opacity(0.28)
        case 2: return FlowTheme.accent.opacity(0.5)
        case 3: return FlowTheme.accent.opacity(0.75)
        default: return FlowTheme.accent
        }
    }
}
