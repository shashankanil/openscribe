import Foundation

/// One thing the user did on a given day: a dictation or a meeting. Built from notes and meeting records.
struct ActivityEvent: Equatable {
    enum Kind: Equatable { case dictation, meeting }

    var date: Date
    var kind: Kind
    /// Dictation: the words that were inserted. Meeting: every word in the transcript.
    var words: Int
    /// Words the user said: the dictation transcript, or the microphone track of a meeting.
    var spokenWords: Int
    var duration: TimeInterval
    var app: String?

    static func wordCount(_ text: String) -> Int { text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count }

    /// Dictations from notes (day notes and older single notes) and meetings from the meeting store. Meeting
    /// entries inside day notes are skipped so a meeting isn't counted twice; screenshots and typed text are not activity.
    static func events(notes: [VoiceNote], meetings: [MeetingRecord]) -> [ActivityEvent] {
        var events: [ActivityEvent] = []
        for note in notes {
            guard let captures = note.captures else {
                let text = note.displayText
                guard !text.isEmpty else { continue }
                events.append(ActivityEvent(date: note.createdAt, kind: .dictation, words: wordCount(text),
                                            spokenWords: wordCount(note.rawText.isEmpty ? text : note.rawText),
                                            duration: note.duration, app: note.sourceApplication))
                continue
            }
            for capture in captures where capture.isVisible && capture.entryKind == .dictation && !capture.text.isEmpty {
                events.append(ActivityEvent(date: capture.createdAt, kind: .dictation, words: wordCount(capture.text),
                                            spokenWords: wordCount(capture.rawText.isEmpty ? capture.text : capture.rawText),
                                            duration: capture.duration, app: capture.sourceApplication))
            }
        }
        for meeting in meetings where meeting.status != .recording {
            let segments = meeting.segments.filter { !$0.text.isEmpty }
            let duration = max(meeting.duration, segments.map { $0.start + $0.duration }.max() ?? 0)
            guard duration > 0 || !segments.isEmpty else { continue }
            events.append(ActivityEvent(date: meeting.createdAt, kind: .meeting,
                                        words: segments.reduce(0) { $0 + wordCount($1.text) },
                                        spokenWords: segments.filter { $0.track == "microphone" }.reduce(0) { $0 + wordCount($1.text) },
                                        duration: duration, app: nil))
        }
        return events
    }
}

/// Totals, streaks, the year calendar and badges. Pure: the calendar and "now" are injected so tests are exact.
struct ActivityStats {
    /// Typing speed used for "time saved": a typical typist manages about 40 words a minute.
    static let typingWordsPerMinute = 40.0

    struct Day: Equatable {
        var date: Date
        var dictations = 0
        var dictatedWords = 0
        var meetings = 0
        var meetingSeconds: TimeInterval = 0
        var spokenWords = 0
        var isActive: Bool { dictations > 0 || meetings > 0 }
        /// What the calendar shades by: words said that day, with a meeting minute counted as 40 words.
        var points: Double { Double(dictatedWords) + meetingSeconds / 60 * ActivityStats.typingWordsPerMinute }
    }

    struct Badge: Identifiable, Equatable {
        var id: String
        var title: String
        var detail: String
        var symbol: String
        /// 0...1; 1 means earned.
        var progress: Double
        var earned: Bool { progress >= 1 }
    }

    let calendar: Calendar
    let today: Date
    private(set) var days: [Date: Day] = [:]

    private(set) var dictations = 0
    private(set) var dictatedWords = 0
    private(set) var dictationSeconds: TimeInterval = 0
    private(set) var meetings = 0
    private(set) var meetingSeconds: TimeInterval = 0
    private(set) var longestMeetingSeconds: TimeInterval = 0
    private(set) var spokenWords = 0
    private(set) var appWords: [String: Int] = [:]
    private var nightOwl = false
    private var earlyBird = false
    /// Points at the 25th, 50th and 75th percentile of active days, for the calendar's shades.
    private var quartiles: [Double] = []

    init(events: [ActivityEvent], now: Date = Date(), calendar: Calendar = .current) {
        self.calendar = calendar
        today = calendar.startOfDay(for: now)
        for event in events {
            let key = calendar.startOfDay(for: event.date)
            var day = days[key] ?? Day(date: key)
            switch event.kind {
            case .dictation:
                dictations += 1
                dictatedWords += event.words
                dictationSeconds += event.duration
                day.dictations += 1
                day.dictatedWords += event.words
                if let app = event.app, !app.isEmpty { appWords[app, default: 0] += event.words }
                let hour = calendar.component(.hour, from: event.date)
                if hour < 5 { nightOwl = true } else if hour < 7 { earlyBird = true }
            case .meeting:
                meetings += 1
                meetingSeconds += event.duration
                longestMeetingSeconds = max(longestMeetingSeconds, event.duration)
                day.meetings += 1
                day.meetingSeconds += event.duration
            }
            spokenWords += event.spokenWords
            day.spokenWords += event.spokenWords
            days[key] = day
        }
        let points = days.values.filter(\.isActive).map(\.points).sorted()
        if !points.isEmpty { quartiles = [0.25, 0.5, 0.75].map { points[Int(Double(points.count - 1) * $0)] } }
    }

    // MARK: Totals

    /// Minutes the dictated words would have taken to type, minus the time spent saying them.
    var timeSavedSeconds: TimeInterval { max(0, Double(dictatedWords) / Self.typingWordsPerMinute * 60 - dictationSeconds) }
    var activeDays: Int { days.values.filter(\.isActive).count }
    var bestDay: Day? { days.values.filter(\.isActive).max { ($0.points, $1.date) < ($1.points, $0.date) } }
    var topApps: [(name: String, words: Int)] {
        appWords.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(5).map { ($0.key, $0.value) }
    }

    // MARK: Streaks

    func day(_ date: Date) -> Day? { days[calendar.startOfDay(for: date)] }
    private func isActive(_ date: Date) -> Bool { day(date)?.isActive ?? false }
    private func shift(_ date: Date, days count: Int) -> Date { calendar.date(byAdding: .day, value: count, to: date)! }

    /// Consecutive active days ending today. A streak stays alive until today ends, so it counts back from
    /// yesterday when today has no activity yet.
    var currentStreak: Int {
        var cursor = isActive(today) ? today : shift(today, days: -1)
        var count = 0
        while isActive(cursor) { count += 1; cursor = shift(cursor, days: -1) }
        return count
    }

    var longestStreak: Int {
        let active = days.values.filter(\.isActive).map(\.date).sorted()
        var best = 0, run = 0
        var previous: Date?
        for date in active {
            run = previous.map { shift($0, days: 1) == date } == true ? run + 1 : 1
            best = max(best, run)
            previous = date
        }
        return best
    }

    var isActiveToday: Bool { isActive(today) }

    // MARK: Calendar

    /// Columns of seven days (one week each, starting on the calendar's first weekday), oldest first, ending
    /// with the current week. Days after today are nil.
    func weeks(count: Int = 53) -> [[Date?]] {
        let weekday = calendar.component(.weekday, from: today)
        let offset = (weekday - calendar.firstWeekday + 7) % 7
        let thisWeekStart = shift(today, days: -offset)
        return (0..<count).reversed().map { back in
            let start = shift(thisWeekStart, days: -7 * back)
            return (0..<7).map { index in
                let date = shift(start, days: index)
                return date > today ? nil : date
            }
        }
    }

    /// 0 for no activity, then 1...4 by quartile of the active days' points, like GitHub's contribution graph.
    func level(for date: Date) -> Int {
        guard let day = day(date), day.isActive else { return 0 }
        return 1 + quartiles.filter { day.points > $0 }.count
    }

    // MARK: Badges

    var badges: [Badge] {
        func ratio(_ value: Double, _ target: Double) -> Double { min(1, value / target) }
        let hoursSaved = timeSavedSeconds / 3600
        return [
            Badge(id: "first-words", title: "First words", detail: "Dictate for the first time", symbol: "waveform",
                  progress: ratio(Double(dictations), 1)),
            Badge(id: "words-1k", title: "Warming up", detail: "1,000 words dictated", symbol: "text.word.spacing",
                  progress: ratio(Double(dictatedWords), 1_000)),
            Badge(id: "words-10k", title: "10K club", detail: "10,000 words dictated", symbol: "text.book.closed",
                  progress: ratio(Double(dictatedWords), 10_000)),
            Badge(id: "words-50k", title: "Novelist", detail: "50,000 words, a novel's worth", symbol: "books.vertical",
                  progress: ratio(Double(dictatedWords), 50_000)),
            Badge(id: "streak-3", title: "On a roll", detail: "3 days in a row", symbol: "flame",
                  progress: ratio(Double(longestStreak), 3)),
            Badge(id: "streak-7", title: "Week warrior", detail: "7 days in a row", symbol: "flame.fill",
                  progress: ratio(Double(longestStreak), 7)),
            Badge(id: "streak-30", title: "Unstoppable", detail: "30 days in a row", symbol: "bolt.fill",
                  progress: ratio(Double(longestStreak), 30)),
            Badge(id: "streak-100", title: "Centurion", detail: "100 days in a row", symbol: "crown.fill",
                  progress: ratio(Double(longestStreak), 100)),
            Badge(id: "meetings-10", title: "Regular", detail: "10 meetings recorded", symbol: "person.2.wave.2",
                  progress: ratio(Double(meetings), 10)),
            Badge(id: "meeting-hour", title: "Marathon", detail: "A meeting of an hour or more", symbol: "timer",
                  progress: ratio(longestMeetingSeconds, 3600)),
            Badge(id: "meetings-10h", title: "In the room", detail: "10 hours of meetings", symbol: "clock.badge.checkmark",
                  progress: ratio(meetingSeconds, 36_000)),
            Badge(id: "saved-1h", title: "Hour back", detail: "1 hour saved typing", symbol: "hourglass",
                  progress: ratio(hoursSaved, 1)),
            Badge(id: "saved-8h", title: "Day off", detail: "8 hours saved typing", symbol: "sun.max.fill",
                  progress: ratio(hoursSaved, 8)),
            Badge(id: "apps-5", title: "Everywhere", detail: "Dictate into 5 different apps", symbol: "square.grid.2x2",
                  progress: ratio(Double(appWords.count), 5)),
            Badge(id: "night-owl", title: "Night owl", detail: "Dictate between midnight and 5 AM", symbol: "moon.stars.fill",
                  progress: nightOwl ? 1 : 0),
            Badge(id: "early-bird", title: "Early bird", detail: "Dictate between 5 and 7 AM", symbol: "sunrise.fill",
                  progress: earlyBird ? 1 : 0),
        ]
    }
}
