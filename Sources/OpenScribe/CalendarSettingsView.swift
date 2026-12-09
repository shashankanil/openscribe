import SwiftUI
import AppKit

struct CalendarSettingsView: View {
    @ObservedObject var app: AppController
    @ObservedObject var calendar: CalendarMeetingController
    @State private var selectedDay = Date()
    @State private var month = Date()
    @State private var showSetup = false
    @State private var excludedTitle = ""
    @State private var sourceFilter = "all"
    private let dates = Calendar.current

    private var visibleEvents: [CalendarMeeting] {
        calendar.displayedEvents.filter { sourceFilter == "all" || $0.calendarID == sourceFilter }
    }
    private var dayEvents: [CalendarMeeting] { CalendarAgenda.events(visibleEvents, on: selectedDay, calendar: dates) }
    private var monthDays: [Date?] { CalendarAgenda.monthDays(month, calendar: dates) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowLayout.sectionSpacing) {
                FlowPageHeader(title: "Calendar", subtitle: "Your schedule, with recording on your terms.") {
                    Button("Recording setup", systemImage: "slider.horizontal.3") { showSetup = true }.buttonStyle(.flowSecondary)
                }
                if !calendar.authorized {
                    HStack(alignment: .top, spacing: 16) {
                        Image(systemName: "calendar").font(.system(size: 20, weight: .medium)).foregroundStyle(FlowTheme.accent)
                            .frame(width: 44, height: 44)
                            .background(FlowTheme.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Bring your meetings into view").font(.system(size: 15, weight: .semibold)).foregroundStyle(FlowTheme.ink)
                            Text("See calendars already synced to your Mac, including Google. You choose which meetings to record.")
                                .font(.system(size: 13)).foregroundStyle(FlowTheme.inkMuted).fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 10) {
                                Button("Allow calendar access") { Task { await calendar.requestAccess() } }.buttonStyle(.flowPrimary)
                                Button("Add a Google account") { addAccount() }.buttonStyle(.flowGhost)
                            }.padding(.top, 10)
                        }
                        Spacer(minLength: 0)
                    }
                    .flowCard(padding: 22)
                } else {
                    HStack {
                        Label(app.settings.calendarEnabled && !app.settings.calendarIDs.isEmpty ? "Meeting prompts on" : "Browsing only", systemImage: app.settings.calendarEnabled ? "bell" : "calendar")
                            .font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
                        Spacer()
                        Picker("Show", selection: $sourceFilter) {
                            Text("All calendars").tag("all")
                            ForEach(calendar.calendars) { Text($0.title + " · " + $0.account).tag($0.id) }
                        }.labelsHidden().frame(maxWidth: 250)
                    }
                    monthView
                    agendaView
                }
                if let error = calendar.error { Text(error).font(.system(size: 12)).foregroundStyle(FlowTheme.recording) }
            }
            .flowPageBody(maxWidth: FlowLayout.wideWidth, top: 28)
        }
        .onAppear { calendar.showMonth(month) }
        .sheet(isPresented: $showSetup) { setup }
    }

    private var monthView: some View {
        VStack(spacing: 18) {
            HStack {
                Text(month.formatted(.dateTime.month(.wide).year())).font(.system(size: 18, weight: .semibold))
                Spacer()
                Button("Today") { month = Date(); selectedDay = month; calendar.showMonth(month) }.buttonStyle(.flow(.secondary, size: .small))
                FlowIconButton(symbol: "chevron.left", help: "Previous month") { moveMonth(-1) }
                FlowIconButton(symbol: "chevron.right", help: "Next month") { moveMonth(1) }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 7), spacing: 5) {
                ForEach(0..<7, id: \.self) { offset in
                    Text(dates.shortWeekdaySymbols[(dates.firstWeekday - 1 + offset) % 7]).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                        .frame(maxWidth: .infinity).padding(.bottom, 5)
                }
                ForEach(monthDays.indices, id: \.self) { index in
                    if let day = monthDays[index] {
                        let events = CalendarAgenda.events(visibleEvents, on: day, calendar: dates)
                        Button { selectedDay = day } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(String(dates.component(.day, from: day))).font(.system(size: 12, weight: dates.isDateInToday(day) ? .bold : .medium))
                                    Spacer()
                                    if dates.isDateInToday(day) { Circle().fill(FlowTheme.accent).frame(width: 5, height: 5) }
                                }
                                ForEach(events.prefix(2)) { event in
                                    Text(event.title).font(.system(size: 10)).lineLimit(1).foregroundStyle(FlowTheme.inkMuted)
                                }
                                if events.count > 2 { Text("+\(events.count - 2) more").font(.system(size: 10)).foregroundStyle(FlowTheme.inkMuted) }
                                Spacer(minLength: 0)
                            }.padding(8).frame(maxWidth: .infinity, minHeight: 74, maxHeight: 74, alignment: .topLeading)
                                .background(dates.isDate(day, inSameDayAs: selectedDay) ? FlowTheme.accentSoft : FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain)
                            .accessibilityLabel(day.formatted(date: .complete, time: .omitted) + ", \(events.count) events")
                    } else { Color.clear.frame(height: 74) }
                }
            }
        }.flowCard(padding: 20)
    }

    private var agendaView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(selectedDay.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(dayEvents.count) events").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
            }
            if dayEvents.isEmpty {
                Label("Nothing scheduled. A little room to breathe.", systemImage: "sun.max")
                    .font(.system(size: 13)).foregroundStyle(FlowTheme.inkMuted).padding(.vertical, 20)
            }
            ForEach(dayEvents) { event in eventRow(event) }
        }.frame(maxWidth: .infinity, alignment: .leading).flowCard(padding: 20)
    }

    private func eventRow(_ event: CalendarMeeting) -> some View {
        let excluded = event.matchesExclusion(app.settings.calendarExcludedTitles)
        let watched = app.settings.calendarEnabled && app.settings.calendarIDs.contains(event.calendarID)
        let eligible = !event.excluded && (!app.settings.calendarMeetingsOnly || event.hasAttendees || event.link != nil)
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(event.isAllDay ? "All day" : event.start.formatted(date: .omitted, time: .shortened)).font(.system(size: 12, weight: .semibold))
                if !event.isAllDay { Text(event.end, style: .time).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted) }
            }.frame(width: 78, alignment: .leading)
            RoundedRectangle(cornerRadius: 2).fill(FlowTheme.accent).frame(width: 3, height: 42)
            VStack(alignment: .leading, spacing: 5) {
                Text(event.title).font(.system(size: 13, weight: .semibold))
                Text(event.calendarName).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                Text(event.end < Date() ? "Ended" : excluded ? "Excluded by title rule" : calendar.isSkipped(event) ? "Recording skipped" : !eligible ? "No recording prompt" : watched ? "Will ask before recording" : "Calendar not watched")
                    .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 8) {
                if let link = event.link { Link("Join", destination: link).font(.system(size: 11.5)) }
                if event.end > Date(), eligible, !excluded {
                    Button(calendar.isSkipped(event) ? "Undo skip" : "Skip recording") {
                        if calendar.isSkipped(event) { calendar.allow(event) } else { calendar.skip(event) }
                    }.buttonStyle(.flow(.secondary, size: .small))
                }
            }
        }.padding(.vertical, 10)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack { Text("Recording setup").font(.title2.bold()); Spacer(); Button("Done") { showSetup = false }.keyboardShortcut(.defaultAction) }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Toggle("Ask to record calendar meetings", isOn: binding(\.calendarEnabled)).toggleStyle(.switch)
                    Text("Calendars to watch").font(.system(size: 15, weight: .semibold))
                    Text("These selections control prompts, not what appears in your calendar.").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                    ForEach(calendar.calendars) { choice in
                        Toggle(choice.title + " · " + choice.account, isOn: Binding(get: { app.settings.calendarIDs.contains(choice.id) }, set: { selected in
                            app.updateSettings { $0.calendarIDs.removeAll { $0 == choice.id }; if selected { $0.calendarIDs.append(choice.id) } }
                            calendar.refresh()
                        }))
                    }
                    HStack { Button("Add account…") { addAccount() }; Button("Refresh calendars") { calendar.refresh() } }
                    Divider()
                    Toggle("Only events with guests or a meeting link", isOn: binding(\.calendarMeetingsOnly))
                    Toggle("Record if unanswered after 60 seconds", isOn: binding(\.calendarAutoStart))
                    Text("With this on, an unanswered prompt starts local recording. Choosing No stops it.").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                    Toggle("Transcribe live after I choose Yes", isOn: binding(\.meetingLiveTranscription))
                    Toggle("Summarize when the meeting ends", isOn: binding(\.calendarSummarize))
                    Divider()
                    Text("Always skip matching titles").font(.system(size: 15, weight: .semibold))
                    HStack {
                        TextField("For example: personal or 1:1", text: $excludedTitle).flowField()
                        Button("Add") {
                            let value = excludedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            app.updateSettings { if !$0.calendarExcludedTitles.contains(value) { $0.calendarExcludedTitles.append(value) } }
                            excludedTitle = ""; calendar.refresh()
                        }.disabled(excludedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    ForEach(app.settings.calendarExcludedTitles, id: \.self) { phrase in
                        HStack { Text(phrase); Spacer(); Button("Remove") { app.updateSettings { $0.calendarExcludedTitles.removeAll { $0 == phrase } }; calendar.refresh() } }
                    }
                    Text("OpenScribe must be running. Recording uses your microphone and system audio. Calendar timing does not confirm that a call is connected.").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                }.padding(.trailing, 8)
            }
        }.padding(26).frame(width: 540, height: 620).background(FlowTheme.background)
    }

    private func moveMonth(_ offset: Int) {
        guard let next = dates.date(byAdding: .month, value: offset, to: month), let start = dates.dateInterval(of: .month, for: next)?.start else { return }
        month = start; selectedDay = start; calendar.showMonth(month)
    }
    private func addAccount() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preferences.internetaccounts") { NSWorkspace.shared.open(url) }
    }
    private func binding(_ key: WritableKeyPath<AppSettings, Bool>) -> Binding<Bool> {
        Binding(get: { app.settings[keyPath: key] }, set: { value in app.updateSettings { $0[keyPath: key] = value }; calendar.refresh() })
    }
}

/// Date arithmetic uses local calendar boundaries, including daylight saving and overnight events.
enum CalendarAgenda {
    static func events(_ events: [CalendarMeeting], on day: Date, calendar: Calendar) -> [CalendarMeeting] {
        guard let interval = calendar.dateInterval(of: .day, for: day) else { return [] }
        return events.filter { $0.start < interval.end && $0.end > interval.start }
    }
    static func monthDays(_ date: Date, calendar: Calendar) -> [Date?] {
        guard let start = calendar.dateInterval(of: .month, for: date)?.start,
              let days = calendar.range(of: .day, in: .month, for: date) else { return [] }
        let offset = (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7
        let values: [Date?] = days.map { calendar.date(byAdding: .day, value: $0 - 1, to: start) }
        let count = offset + values.count
        return Array(repeating: nil, count: offset) + values + Array(repeating: nil, count: (7 - count % 7) % 7)
    }
}
