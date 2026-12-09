import XCTest
@testable import OpenScribe

final class ActivityStatsTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 1 // Sunday, like GitHub
        return calendar
    }()

    /// Wednesday 2026-12-09, 15:00 UTC.
    private var now: Date { date(2026, 12, 9, hour: 15) }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func dictation(_ date: Date, words: Int = 10, seconds: TimeInterval = 5, app: String? = "Notes") -> ActivityEvent {
        ActivityEvent(date: date, kind: .dictation, words: words, spokenWords: words, duration: seconds, app: app)
    }

    private func meeting(_ date: Date, seconds: TimeInterval, spoken: Int = 0) -> ActivityEvent {
        ActivityEvent(date: date, kind: .meeting, words: spoken * 2, spokenWords: spoken, duration: seconds, app: nil)
    }

    private func stats(_ events: [ActivityEvent]) -> ActivityStats { ActivityStats(events: events, now: now, calendar: calendar) }

    // MARK: Events

    func testEventsCountVisibleDictationsAndMeetingsOnce() {
        let day = date(2026, 12, 8)
        func capture(_ text: String, kind: CaptureKind? = nil, superseded: Bool? = nil, raw: String = "") -> NoteCapture {
            NoteCapture(id: UUID(), createdAt: day, title: "", rawText: raw, text: text, duration: 4, sourceApplication: "Slack",
                        kind: kind, superseded: superseded)
        }
        var dayNote = VoiceNote(title: "Today", rawText: "", cleanedText: "", duration: 0)
        dayNote.captures = [
            capture("send the draft tomorrow", raw: "um send the the draft tomorrow"),
            capture("old version", superseded: true),
            capture("a meeting summary in the day note", kind: .meeting),
            capture("typed by hand", kind: .text),
            capture("", kind: .screenshot),
        ]
        let legacy = VoiceNote(title: "Old", rawText: "one two three", cleanedText: "One, two, three.", duration: 2)
        var record = MeetingRecord(title: "Sync", settings: AppSettings())
        record.status = .ready
        record.duration = 600
        record.segments = [
            MeetingSegment(id: "a", track: "microphone", start: 0, duration: 30, text: "I will ship it"),
            MeetingSegment(id: "b", track: "system", start: 30, duration: 30, text: "Great, thanks"),
        ]
        var live = MeetingRecord(title: "Live", settings: AppSettings())
        live.status = .recording
        live.duration = 100

        let events = ActivityEvent.events(notes: [dayNote, legacy], meetings: [record, live])
        XCTAssertEqual(events.filter { $0.kind == .dictation }.count, 2)
        let first = events.first { $0.app == "Slack" }
        XCTAssertEqual(first?.words, 4)
        XCTAssertEqual(first?.spokenWords, 6, "spoken words come from the raw transcript")
        XCTAssertEqual(events.first { $0.kind == .dictation && $0.app == nil }?.words, 3)
        let meetings = events.filter { $0.kind == .meeting }
        XCTAssertEqual(meetings.count, 1, "a meeting still recording isn't counted yet")
        XCTAssertEqual(meetings.first?.spokenWords, 4)
        XCTAssertEqual(meetings.first?.words, 6)
        XCTAssertEqual(meetings.first?.duration, 600)
    }

    // MARK: Totals

    func testTotalsAndTimeSaved() {
        let s = stats([dictation(date(2026, 12, 9), words: 400, seconds: 120), dictation(date(2026, 12, 8), words: 400, seconds: 120),
                       meeting(date(2026, 12, 7), seconds: 1800, spoken: 50)])
        XCTAssertEqual(s.dictations, 2)
        XCTAssertEqual(s.dictatedWords, 800)
        XCTAssertEqual(s.meetings, 1)
        XCTAssertEqual(s.meetingSeconds, 1800)
        XCTAssertEqual(s.spokenWords, 850)
        // 800 words at 40 wpm = 20 minutes of typing, minus 4 minutes of speaking.
        XCTAssertEqual(s.timeSavedSeconds, 16 * 60, accuracy: 0.001)
        XCTAssertEqual(s.activeDays, 3)
    }

    func testTimeSavedNeverNegative() {
        XCTAssertEqual(stats([dictation(now, words: 1, seconds: 60)]).timeSavedSeconds, 0)
    }

    // MARK: Streaks

    func testCurrentStreakIncludesToday() {
        let s = stats([dictation(date(2026, 12, 9)), dictation(date(2026, 12, 8)), dictation(date(2026, 12, 7)), dictation(date(2026, 12, 5))])
        XCTAssertEqual(s.currentStreak, 3)
        XCTAssertTrue(s.isActiveToday)
    }

    func testStreakStaysAliveUntilTodayEnds() {
        let s = stats([dictation(date(2026, 12, 8)), dictation(date(2026, 12, 7))])
        XCTAssertEqual(s.currentStreak, 2)
        XCTAssertFalse(s.isActiveToday)
    }

    func testStreakBreaksAfterAMissedDay() {
        XCTAssertEqual(stats([dictation(date(2026, 12, 7)), dictation(date(2026, 12, 6))]).currentStreak, 0)
    }

    func testLongestStreakAcrossMonthBoundaryAndMeetings() {
        let s = stats([dictation(date(2026, 11, 29)), meeting(date(2026, 11, 30), seconds: 60), dictation(date(2026, 12, 1)),
                       dictation(date(2026, 12, 2)), dictation(date(2026, 12, 2, hour: 20)), dictation(date(2026, 12, 9))])
        XCTAssertEqual(s.longestStreak, 4)
        XCTAssertEqual(s.currentStreak, 1)
    }

    // MARK: Calendar

    func testWeeksEndWithTodayAndHideTheFuture() {
        let weeks = stats([]).weeks()
        XCTAssertEqual(weeks.count, 53)
        XCTAssertTrue(weeks.allSatisfy { $0.count == 7 })
        let last = weeks.last!
        XCTAssertEqual(last[0], date(2026, 12, 6, hour: 0), "weeks start on Sunday")
        XCTAssertEqual(last[3], date(2026, 12, 9, hour: 0), "today is Wednesday")
        XCTAssertNil(last[4])
        XCTAssertEqual(weeks.first?.first!, date(2025, 12, 7, hour: 0))
    }

    func testLevelsFollowQuartiles() {
        let s = stats([dictation(date(2026, 12, 1), words: 10), dictation(date(2026, 12, 2), words: 20),
                       dictation(date(2026, 12, 3), words: 30), dictation(date(2026, 12, 4), words: 40),
                       dictation(date(2026, 12, 5), words: 500)])
        XCTAssertEqual(s.level(for: date(2026, 11, 30)), 0)
        XCTAssertEqual(s.level(for: date(2026, 12, 1)), 1)
        XCTAssertEqual(s.level(for: date(2026, 12, 5)), 4)
        XCTAssertTrue((1...4).contains(s.level(for: date(2026, 12, 3))))
        XCTAssertEqual(s.bestDay?.date, date(2026, 12, 5, hour: 0))
    }

    func testAMeetingAloneStillShadesItsDay() {
        XCTAssertEqual(stats([meeting(date(2026, 12, 2), seconds: 60)]).level(for: date(2026, 12, 2)), 1)
    }

    // MARK: Badges

    func testBadges() {
        let s = stats([dictation(date(2026, 12, 9, hour: 2), words: 600, app: "Slack"), dictation(date(2026, 12, 8, hour: 6), words: 600, app: "Mail"),
                       dictation(date(2026, 12, 7), words: 100, app: "Notes"), meeting(date(2026, 12, 6), seconds: 3700)])
        let badges = Dictionary(uniqueKeysWithValues: s.badges.map { ($0.id, $0) })
        XCTAssertTrue(badges["first-words"]!.earned)
        XCTAssertTrue(badges["words-1k"]!.earned)
        XCTAssertEqual(badges["words-10k"]!.progress, 0.13, accuracy: 0.0001)
        XCTAssertTrue(badges["streak-3"]!.earned, "dictations and the meeting make four days in a row")
        XCTAssertFalse(badges["streak-7"]!.earned)
        XCTAssertTrue(badges["meeting-hour"]!.earned)
        XCTAssertTrue(badges["night-owl"]!.earned)
        XCTAssertTrue(badges["early-bird"]!.earned)
        XCTAssertEqual(badges["apps-5"]!.progress, 0.6, accuracy: 0.0001)
        XCTAssertEqual(Set(s.badges.map(\.id)).count, s.badges.count, "badge ids are unique")
    }

    func testNoActivity() {
        let s = stats([])
        XCTAssertEqual(s.currentStreak, 0)
        XCTAssertEqual(s.longestStreak, 0)
        XCTAssertNil(s.bestDay)
        XCTAssertTrue(s.badges.allSatisfy { !$0.earned })
    }
}
