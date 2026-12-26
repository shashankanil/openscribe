import XCTest
@testable import OpenScribeContext

/// The meeting tools against an isolated temp profile: a Claude Code summary (`ai/insights.json`) on the
/// planning meeting, meeting memory with one item ticked off, and the plain LM summary on the retro.
final class MeetingToolsTests: XCTestCase {
    private var fixture: FixtureProfile!
    private var cache: ContextLibraryCache!
    private var library: ContextLibrary { cache.library() }
    private let planning = FixtureProfile.planningMeetingID
    private let retro = FixtureProfile.retroMeetingID

    override func setUpWithError() throws {
        fixture = try FixtureProfile()
        try writeInsights()
        try writeMemory(sendStatus: "resolved")
        cache = ContextLibraryCache(root: fixture.root)
    }

    override func tearDown() { fixture.remove() }

    private func call(_ name: String, _ arguments: [String: JSONValue] = [:]) throws -> ContextTools.Result {
        try ContextTools.call(name, arguments: arguments, library: library, now: fixture.now)
    }

    private var insightsURL: URL { fixture.root.appendingPathComponent("Meetings/\(planning)/ai/insights.json") }

    private func writeInsights() throws {
        let insights: [String: Any] = [
            "schemaVersion": 1, "overview": "Launch moves to March; Priya owns the budget.", "suggestedTitle": "Launch timing and budget",
            "topics": [["id": "t1", "title": "Launch timing", "summary": "The launch slips to March.", "start": 0, "end": 20, "segmentIds": [],
                        "sentiment": "neutral", "energy": "medium", "cues": []],
                       ["id": "t2", "title": "Hiring", "summary": "", "start": 40, "end": 50, "segmentIds": [], "sentiment": "neutral", "energy": "medium", "cues": []]],
            "decisions": [["id": "d1", "text": "Launch moves to March", "topicId": "t1", "at": 5, "madeBy": ["S1"], "segmentIds": []]],
            "actionItems": [["id": "a1", "text": "Send the revised budget to finance", "owner": "Priya", "due": "2026-11-20", "topicId": "t1", "at": 11, "segmentIds": []],
                            ["id": "a2", "text": "Book the Zürich offsite venue", "owner": "Shashank", "dueText": "next week", "at": 40, "segmentIds": []]],
            "openQuestions": [["id": "q1", "text": "Do we need a second QA pass?", "raisedBy": "Arjun", "at": 15]],
            "parkingLot": [["id": "p1", "text": "Pricing for teams"]],
            // Never exposed by the tools.
            "attendees": [["name": "Priya", "email": "priya@example.com", "source": "calendar", "attended": true, "speakerIds": []]],
            "followUpEmails": [["topicId": "t1", "to": ["priya@example.com"], "subject": "Budget", "body": "PRIVATE DRAFT"]],
            "speakers": [], "carryOverResolutions": [], "talkTime": [], "language": ["primary": "en", "others": []],
            "generatedBy": "Claude Code · Sonnet", "generatedAt": fixture.iso(fixture.ago(hours: 2)),
        ]
        try fixture.writeJSON(insights, to: insightsURL)
    }

    private func writeMemory(sendStatus: String) throws {
        let memory: [String: Any] = ["items": [
            ["ref": "\(planning)/a1", "kind": "action", "text": "Send the revised budget to finance", "status": sendStatus,
             "meetingID": planning, "meetingTitle": "Planning sync", "meetingDate": fixture.iso(fixture.ago(hours: 3)), "people": [],
             "ticket": ["platform": "linear", "key": "ENG-42", "url": "https://linear.app/x/ENG-42"]],
        ], "threads": [], "decisions": [], "retained": []]
        try fixture.writeJSON(memory, to: fixture.root.appendingPathComponent("MeetingMemory/memory.json"))
    }

    func testGetMeetingIncludesStructuredSummaryButNotPrivateExtras() throws {
        let result = try call("get_meeting", ["id": .string(planning)])
        let s = try XCTUnwrap(result.structured)
        XCTAssertEqual(s["summarySource"], "agent")
        XCTAssertEqual(s["overview"], "Launch moves to March; Priya owns the budget.")
        XCTAssertEqual(s["topics"]?.arrayValue?.compactMap { $0["title"]?.stringValue }, ["Launch timing", "Hiring"])
        XCTAssertEqual(s["decisions"]?.arrayValue?.first?["topic"], "Launch timing")
        XCTAssertEqual(s["decisions"]?.arrayValue?.first?["timestamp"], "00:05")
        let items = try XCTUnwrap(s["actionItemDetails"]?.arrayValue)
        XCTAssertEqual(items.map { $0["status"] }, ["resolved", "open"])
        XCTAssertEqual(items.first?["owner"], "Priya")
        XCTAssertEqual(items.first?["due"], "2026-11-20")
        XCTAssertEqual(items.first?["ticket"], "ENG-42 https://linear.app/x/ENG-42")
        XCTAssertEqual(items.last?["dueText"], "next week")
        XCTAssertEqual(s["openQuestions"]?.arrayValue?.first?["raisedBy"], "Arjun")
        XCTAssertEqual(s["deferred"]?.arrayValue?.first?["text"], "Pricing for teams")
        XCTAssertEqual(s["hasTranscript"], true)
        XCTAssertEqual(s["notes"], "Ask about **headcount**.")
        // The plain list stays as before, for clients that already read it.
        XCTAssertEqual(s["actionItems"]?.arrayValue?.count, 2)
        XCTAssertTrue(result.text.contains("## Action item status"), result.text)
        XCTAssertTrue(result.text.contains("[x] Send the revised budget to finance (owner: Priya · due: 2026-11-20 · resolved · ticket: ENG-42"), result.text)
        XCTAssertTrue(result.text.contains("`get_transcript`"))
        for leaked in ["priya@example.com", "PRIVATE DRAFT"] {
            XCTAssertFalse(result.text.contains(leaked))
            XCTAssertFalse(s.serialized().contains(leaked), leaked)
        }
    }

    func testFallsBackToLanguageModelSummary() throws {
        let s = try XCTUnwrap(call("get_meeting", ["id": .string(retro)]).structured)
        XCTAssertEqual(s["summarySource"], "summary")
        XCTAssertEqual(s["actionItemDetails"]?.arrayValue?.compactMap { $0["text"]?.stringValue }, ["Speed up CI"])
        XCTAssertEqual(s["actionItemDetails"]?.arrayValue?.first?["timestamp"], "00:00")
        XCTAssertEqual(s["decisions"]?.arrayValue?.count, 0)
    }

    func testListActionItemsFiltersByStatusOwnerAndMeeting() throws {
        let open = try call("list_action_items", ["status": "open"])
        XCTAssertEqual(open.structured?["actionItems"]?.arrayValue?.compactMap { $0["text"]?.stringValue }, ["Book the Zürich offsite venue"])
        XCTAssertTrue(open.text.hasPrefix("1 open action item from 1 meeting in the last 14 days."), open.text)

        let done = try call("list_action_items", ["status": "done"])
        XCTAssertEqual(done.structured?["actionItems"]?.arrayValue?.first?["owner"], "Priya")

        let priya = try call("list_action_items", ["owner": "priya", "days": 30])
        XCTAssertEqual(priya.structured?["actionItems"]?.arrayValue?.count, 1)

        let one = try call("list_action_items", ["meetingId": .string(retro)])
        XCTAssertEqual(one.structured?["actionItems"]?.arrayValue?.compactMap { $0["text"]?.stringValue }, ["Speed up CI"], "meetingId ignores days")

        let query = try call("list_action_items", ["query": "zurich", "days": 30])
        XCTAssertEqual(query.structured?["actionItems"]?.arrayValue?.count, 1)

        XCTAssertTrue(try call("list_action_items", ["status": "maybe"]).isError)
        XCTAssertTrue(try call("list_action_items", ["meetingId": .string(FixtureProfile.manualNoteID)]).isError)
    }

    func testListDecisions() throws {
        let all = try call("list_decisions")
        let decisions = try XCTUnwrap(all.structured?["decisions"]?.arrayValue)
        XCTAssertEqual(decisions.compactMap { $0["text"]?.stringValue }, ["Launch moves to March"])
        XCTAssertEqual(decisions.first?["meetingTitle"], "Planning sync")
        XCTAssertTrue(all.text.contains("- Launch moves to March (Launch timing · at 00:05)"), all.text)
        XCTAssertEqual(try call("list_decisions", ["query": "march"]).structured?["decisions"]?.arrayValue?.count, 1)
        XCTAssertEqual(try call("list_decisions", ["query": "pricing"]).structured?["decisions"]?.arrayValue?.count, 0)
        XCTAssertEqual(try call("list_decisions", ["meetingId": .string(retro)]).structured?["decisions"]?.arrayValue?.count, 0)
    }

    func testDecisionKeepsItsCondition() throws {
        try fixture.writeJSON(["schemaVersion": 2, "decisions": [["id": "d1", "text": "Release on Friday", "condition": "QA approves it"]]] as [String: Any], to: insightsURL)
        XCTAssertTrue(try call("list_decisions").text.contains("Release on Friday (condition: QA approves it)"))
        XCTAssertEqual(try call("list_decisions", ["query": "QA"]).structured?["decisions"]?.arrayValue?.count, 1)
    }

    func testListMeetings() throws {
        let result = try call("list_meetings")
        let rows = try XCTUnwrap(result.structured?["meetings"]?.arrayValue)
        XCTAssertEqual(rows.compactMap { $0["id"]?.stringValue }, [planning, retro])
        XCTAssertEqual(rows.first?["decisionCount"], 1)
        XCTAssertEqual(rows.first?["actionItemCount"], 2)
        XCTAssertEqual(rows.first?["openActionItemCount"], 1)
        XCTAssertEqual(rows.first?["hasNotes"], true)
        XCTAssertEqual(rows.last?["status"], "interrupted")
        XCTAssertEqual(try call("list_meetings", ["query": "headcount"]).structured?["meetings"]?.arrayValue?.count, 1)
        XCTAssertEqual(try call("list_meetings", ["days": 1]).structured?["meetings"]?.arrayValue?.count, 1)
    }

    func testGetTranscriptSearchRangeAndPaging() throws {
        let full = try call("get_transcript", ["id": .string(planning)])
        let passages = try XCTUnwrap(full.structured?["passages"]?.arrayValue)
        XCTAssertEqual(full.structured?["totalPassages"]?.intValue, passages.count)
        XCTAssertEqual(passages.first?["speaker"], "Me")
        XCTAssertEqual(full.structured?["nextCursor"], .null)

        let hits = try call("get_transcript", ["id": .string(planning), "query": "hiring", "context": 0])
        XCTAssertEqual(hits.structured?["passages"]?.arrayValue?.compactMap { $0["timestamp"]?.stringValue }, ["00:40"])
        XCTAssertEqual(hits.structured?["matchedPassages"], 1)

        let range = try call("get_transcript", ["id": .string(planning), "from": "00:30", "to": 60])
        XCTAssertEqual(range.structured?["passages"]?.arrayValue?.compactMap { $0["timestamp"]?.stringValue }, ["00:40"])

        XCTAssertTrue(try call("get_transcript", ["id": .string(planning), "from": "soon"]).isError)
        XCTAssertTrue(try call("get_transcript", ["id": "nope"]).isError)
    }

    func testTranscriptPagingWithCursor() throws {
        let segments = (0..<40).map { FixtureProfile.segment("long/\($0).wav", $0 % 2 == 0 ? "microphone" : "system", Double($0 * 100), 5,
                                                              String(repeating: "word\($0) ", count: 60)) }
        let id = "AAAAAAAA-0000-0000-0000-0000000000FF"
        try fixture.writeJSON(FixtureProfile.meeting(id: id, title: "Long one", createdAt: fixture.ago(hours: 1), duration: 4_000,
                                                     segments: segments, summary: nil, userNotes: nil), to: fixture.meetingURL(id))
        var cursor: JSONValue = 0
        var seen: [Int] = []
        repeat {
            let page = try call("get_transcript", ["id": .string(id), "cursor": cursor, "maxCharacters": 2_000])
            seen += page.structured?["passages"]?.arrayValue?.compactMap { $0["index"]?.intValue } ?? []
            cursor = page.structured?["nextCursor"] ?? .null
        } while cursor != .null && seen.count < 100
        XCTAssertEqual(seen, Array(0..<40))
    }

    func testCacheNoticesNewSummaryAndStatusChanges() throws {
        XCTAssertEqual(try call("list_action_items", ["status": "open"]).structured?["actionItems"]?.arrayValue?.count, 1)
        try writeMemory(sendStatus: "open")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: fixture.root.appendingPathComponent("MeetingMemory/memory.json").path)
        XCTAssertEqual(try call("list_action_items", ["status": "open"]).structured?["actionItems"]?.arrayValue?.count, 2)
        try FileManager.default.removeItem(at: insightsURL)
        XCTAssertEqual(try call("get_meeting", ["id": .string(planning)]).structured?["summarySource"], "summary")
    }

    func testCloudSyncDocumentIsUnchanged() throws {
        // Highlights are local-only: the normalized document (what cloud sync uploads) doesn't change with insights.json.
        let withInsights = try XCTUnwrap(library.document(id: planning))
        try FileManager.default.removeItem(at: insightsURL)
        let without = try XCTUnwrap(ContextLibrary.load(root: fixture.root).document(id: planning))
        XCTAssertEqual(withInsights, without)
    }

    func testAllToolsAreReadOnlyAndDiscoverable() {
        let tools = ContextTools.definitions
        XCTAssertEqual(tools.compactMap { $0["name"]?.stringValue }, ContextTools.names)
        for tool in tools {
            XCTAssertEqual(tool["annotations"]?["readOnlyHint"], true)
            XCTAssertEqual(tool["annotations"]?["destructiveHint"], false)
            XCTAssertFalse(tool["description"]?.stringValue?.isEmpty ?? true)
        }
        for name in ["list_meetings", "get_transcript", "list_decisions", "list_action_items", "get_meeting"] {
            XCTAssertTrue(MCPServer.instructions.contains("`\(name)`"), name)
        }
    }
}
