import XCTest
@testable import OpenScribe

/// When a Claude Code title suggestion may replace a meeting's title. Records are built in memory; nothing
/// touches the user's meetings folder.
final class MeetingTitlePolicyTests: XCTestCase {
    private func record(_ title: String, at date: Date = Date()) -> MeetingRecord {
        var record = MeetingRecord(title: title, settings: AppSettings())
        record.createdAt = date
        return record
    }

    func testDefaultTitleIsReplacedAndRefreshedUntilTheUserRenames() {
        let start = Date()
        var meeting = record(MeetingRecord.placeholderTitle(for: start.addingTimeInterval(20)), at: start)
        XCTAssertEqual(meeting.effectiveTitleSource, .placeholder)

        XCTAssertTrue(meeting.receiveTitleSuggestion("\"Launch timing and budget.\""))
        XCTAssertEqual(meeting.title, "Launch timing and budget")
        XCTAssertEqual(meeting.effectiveTitleSource, .suggested)

        // A regenerated summary (e.g. after a transcript edit) may refresh its own suggestion.
        XCTAssertTrue(meeting.receiveTitleSuggestion("Launch moved to March"))
        XCTAssertEqual(meeting.title, "Launch moved to March")

        // The user renames it: from then on it's theirs.
        meeting.title = "Atlas launch review"
        XCTAssertEqual(meeting.effectiveTitleSource, .manual)
        XCTAssertFalse(meeting.receiveTitleSuggestion("Something else entirely"))
        XCTAssertEqual(meeting.title, "Atlas launch review")
        XCTAssertEqual(meeting.pendingTitleSuggestion, "Something else entirely", "still offered, never forced")
    }

    func testManualCalendarAndImportedTitlesArePreserved() {
        var typed = record("Weekly 1:1 with Mira")
        XCTAssertFalse(typed.receiveTitleSuggestion("Hiring plan"))
        XCTAssertEqual(typed.title, "Weekly 1:1 with Mira")
        XCTAssertEqual(typed.titleSuggestion, "Hiring plan")

        // Calendar fallbacks such as "Meeting" stay too: the event is the source of truth.
        var calendar = record("Meeting")
        calendar.calendarEventID = "event-1"
        XCTAssertEqual(calendar.effectiveTitleSource, .calendar)
        XCTAssertFalse(calendar.receiveTitleSuggestion("Hiring plan"))
        XCTAssertEqual(calendar.title, "Meeting")

        var imported = record(MeetingRecord.placeholderTitle(for: Date()))
        imported.titleSource = .imported
        XCTAssertFalse(imported.receiveTitleSuggestion("Hiring plan"))
        XCTAssertEqual(imported.effectiveTitleSource, .imported)
    }

    func testPlaceholderDetectionIsStrict() {
        let start = Date(timeIntervalSince1970: 1_795_000_000)
        XCTAssertTrue(MeetingRecord.isPlaceholderTitle("", createdAt: start))
        XCTAssertTrue(MeetingRecord.isPlaceholderTitle("Untitled meeting", createdAt: start))
        XCTAssertTrue(MeetingRecord.isPlaceholderTitle(MeetingRecord.placeholderTitle(for: start), createdAt: start))
        // A date the user typed, or the default for a different time, is not this meeting's default.
        XCTAssertFalse(MeetingRecord.isPlaceholderTitle(MeetingRecord.placeholderTitle(for: start.addingTimeInterval(86_400)), createdAt: start))
        XCTAssertFalse(MeetingRecord.isPlaceholderTitle("Meeting with legal", createdAt: start))
    }

    func testUnusableSuggestionsChangeNothing() {
        var meeting = record("")
        XCTAssertFalse(meeting.receiveTitleSuggestion("Meeting"))
        XCTAssertFalse(meeting.receiveTitleSuggestion("Call with [phone 1]"))
        XCTAssertFalse(meeting.receiveTitleSuggestion(nil))
        XCTAssertEqual(meeting.title, "")
        XCTAssertNil(meeting.titleSuggestion)
    }

    func testAcceptingASuggestionMakesItTheUsersTitle() {
        var meeting = record("Weekly 1:1 with Mira")
        meeting.receiveTitleSuggestion("Hiring plan")
        XCTAssertTrue(meeting.acceptTitleSuggestion())
        XCTAssertEqual(meeting.title, "Hiring plan")
        XCTAssertEqual(meeting.effectiveTitleSource, .manual)
        XCTAssertNil(meeting.pendingTitleSuggestion)
        XCTAssertFalse(meeting.receiveTitleSuggestion("Later idea"))
        XCTAssertEqual(meeting.title, "Hiring plan")
    }

    func testTitleFieldsRoundTripAndOldRecordsDecode() throws {
        var meeting = record("")
        meeting.receiveTitleSuggestion("Launch timing")
        let decoded = try JSONDecoder().decode(MeetingRecord.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(decoded.title, "Launch timing")
        XCTAssertEqual(decoded.autoTitle, "Launch timing")
        XCTAssertEqual(decoded.titleSource, .suggested)

        // Saved before these fields existed.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record("Old one"))) as? [String: Any])
        for key in ["titleSource", "titleSuggestion", "autoTitle"] { object[key] = nil }
        let old = try JSONDecoder().decode(MeetingRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.titleSource)
        XCTAssertEqual(old.effectiveTitleSource, .manual)

        // A source written by a newer version is treated as manual, never overwritten.
        object["titleSource"] = "fromTheFuture"
        let future = try JSONDecoder().decode(MeetingRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(future.titleSource, .manual)
    }

    func testRegeneratingATitleReplacesEvenAManualOneAndIgnoresJunk() {
        var meeting = record("Atlas launch review")
        meeting.titleSource = .manual
        XCTAssertFalse(meeting.useGeneratedTitle("   "))
        XCTAssertEqual(meeting.title, "Atlas launch review")
        XCTAssertTrue(meeting.useGeneratedTitle("\"Interview with Lakshay.\""))
        XCTAssertEqual(meeting.title, "Interview with Lakshay")
        XCTAssertEqual(meeting.effectiveTitleSource, .suggested)
        XCTAssertFalse(meeting.useGeneratedTitle("Interview with Lakshay"), "The same title again changes nothing")
    }

    func testTitleIsWrittenFromTheBestTextAvailable() {
        var meeting = record("Meeting")
        XCTAssertNil(MeetingIntelligence.titleSourceText(meeting))
        meeting.segments = [MeetingSegment(id: "a", track: "system", start: 0, duration: 1, text: "We talked budgets.")]
        XCTAssertEqual(MeetingIntelligence.titleSourceText(meeting)?.contains("budgets"), true)
        meeting.editedSummary = "Hiring plan for Q1."
        XCTAssertEqual(MeetingIntelligence.titleSourceText(meeting), "Hiring plan for Q1.")
        meeting.editedSummary = String(repeating: "x", count: 20_000)
        XCTAssertLessThanOrEqual(MeetingIntelligence.titleSourceText(meeting)?.count ?? 0, 12_000)
    }

    func testOnlyStoppedMeetingsWithASourceCanContinue() {
        var meeting = record("Standup")
        meeting.includesMicrophone = true
        for status in MeetingStatus.allCases {
            meeting.status = status
            XCTAssertEqual(MeetingController.canContinue(meeting), [.saved, .ready, .interrupted, .failed].contains(status), status.rawValue)
        }
        meeting.status = .ready
        meeting.includesMicrophone = false
        meeting.includesSystemAudio = false
        XCTAssertFalse(MeetingController.canContinue(meeting))
    }

    func testOnlyEmptyFailedStartsAreCleanedUp() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{}".utf8).write(to: folder.appendingPathComponent("meeting.json"))
        var meeting = record("Meeting")
        meeting.status = .failed
        XCTAssertTrue(MeetingStore.isEmptyFailedStart(meeting, directory: folder))
        meeting.userNotes = "Agenda"
        XCTAssertFalse(MeetingStore.isEmptyFailedStart(meeting, directory: folder), "Notes are worth keeping")
        meeting.userNotes = nil
        let part = folder.appendingPathComponent("part/microphone")
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
        XCTAssertTrue(MeetingStore.isEmptyFailedStart(meeting, directory: folder), "A start that never wrote audio leaves only empty folders")
        try Data([0]).write(to: part.appendingPathComponent("chunk-00000.wav"))
        XCTAssertFalse(MeetingStore.isEmptyFailedStart(meeting, directory: folder), "Recorded audio is never deleted")
        meeting.status = .ready
        XCTAssertFalse(MeetingStore.isEmptyFailedStart(meeting, directory: folder))
    }
}
