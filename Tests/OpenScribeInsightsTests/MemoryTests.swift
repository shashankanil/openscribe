import Foundation
import OpenScribeContext
import XCTest
@testable import OpenScribeInsights

final class MeetingMemoryTests: XCTestCase {
    let day: TimeInterval = 86_400
    let invitees = [Invitee(name: "Shashank", email: "s@x.com", isCurrentUser: true), Invitee(name: "Priya Raman", email: "priya@x.com")]

    func firstMeeting() -> MeetingInsights {
        var insights = MeetingInsights()
        insights.topics = [.init(id: "t1", title: "Pricing for Pro tier", summary: "Compared 399 and 499 monthly pricing with UPI billing", start: 0, end: 600)]
        insights.decisions = [.init(id: "d1", text: "Pro tier is 499 a month", topicId: "t1", at: 300)]
        insights.actionItems = [.init(id: "a1", text: "Check UPI autopay with Razorpay", owner: "Shashank", at: 320)]
        insights.openQuestions = [.init(id: "q1", text: "Annual discount?")]
        insights.attendees = [.init(name: "Priya Raman", email: "priya@x.com", source: .both, attended: true)]
        return insights
    }

    func testCarryOverAndResolution() {
        var memory = MeetingMemory()
        let start = Date(timeIntervalSince1970: 1_000 * day)
        memory.ingest(meetingID: "m1", title: "Pricing sync", date: start, invitees: invitees, insights: firstMeeting())
        let people = MeetingMemory.keys(for: [], invitees: [Invitee(name: "Priya Raman", email: "priya@x.com")])
        let carried = memory.carryOver(people: people, before: start.addingTimeInterval(7 * day))
        XCTAssertEqual(Set(carried.map(\.ref)), ["m1/a1", "m1/q1"])
        XCTAssertTrue(memory.carryOver(people: ["someone@else.com"], before: start.addingTimeInterval(7 * day)).isEmpty, "only with the same people")

        var second = MeetingInsights()
        second.topics = [.init(id: "t1", title: "Pricing follow-up", summary: "UPI autopay works", start: 0, end: 100, recurringTopicId: memory.threads[0].id)]
        second.carryOverResolutions = [.init(itemRef: "m1/a1", status: .resolved, evidence: "Razorpay supports it")]
        memory.ingest(meetingID: "m2", title: "Weekly", date: start.addingTimeInterval(7 * day), invitees: invitees, insights: second)
        XCTAssertEqual(memory.items.first { $0.ref == "m1/a1" }?.status, .resolved)
        XCTAssertEqual(memory.threads.count, 1, "the recurring topic joins the existing thread")
        XCTAssertEqual(memory.threadMeetingCount(memory.threads[0].id), 2)

        // Re-summarizing m2 without the resolution reopens the item instead of duplicating anything.
        second.carryOverResolutions = []
        memory.ingest(meetingID: "m2", title: "Weekly", date: start.addingTimeInterval(7 * day), invitees: invitees, insights: second)
        XCTAssertEqual(memory.items.first { $0.ref == "m1/a1" }?.status, .open)
        XCTAssertEqual(memory.threads[0].occurrences.count, 2)
    }

    func testTopicCandidatesFavourSharedWordsAndPeople() {
        var memory = MeetingMemory()
        memory.ingest(meetingID: "m1", title: "Pricing sync", date: Date(timeIntervalSince1970: 0), invitees: invitees, insights: firstMeeting())
        let candidates = memory.topicCandidates(transcript: "let's revisit the pro tier pricing and upi billing", people: ["priya@x.com"], before: Date())
        XCTAssertEqual(candidates.first?.title, "Pricing for Pro tier")
        XCTAssertEqual(candidates.first?.recentDecisions, ["Pro tier is 499 a month"])
        XCTAssertTrue(memory.topicCandidates(transcript: "hiring an ios engineer", people: [], before: Date()).isEmpty)
    }

    func testBriefAndSearch() {
        var memory = MeetingMemory()
        let date = Date(timeIntervalSince1970: 1_000 * day)
        memory.ingest(meetingID: "m1", title: "Pricing sync", date: date, invitees: invitees, insights: firstMeeting())
        let brief = BriefBuilder.build(title: "Weekly", start: date.addingTimeInterval(day), invitees: [Invitee(name: "Priya Raman", email: "priya@x.com")], memory: memory)
        XCTAssertEqual(brief.openActions.map(\.text), ["Check UPI autopay with Razorpay"])
        XCTAssertEqual(brief.openQuestions.count, 1)
        XCTAssertEqual(brief.recentDecisions.count, 1)
        XCTAssertEqual(brief.headline, "1 open action item, 1 open question and 1 recent decision with these people.")
        XCTAssertTrue(BriefBuilder.build(title: "Other", start: date.addingTimeInterval(day), invitees: [Invitee(name: "Zed")], memory: memory).isEmpty)

        let hits = MeetingSearch.search("pricing", memory: memory)
        XCTAssertEqual(hits.first?.kind, .decision, "decisions rank above topics for the same match")
        XCTAssertTrue(hits.contains { $0.kind == .topic && $0.text == "Pricing for Pro tier" })
        XCTAssertTrue(MeetingSearch.search("razor", memory: memory).contains { $0.kind == .action }, "prefixes match")
        XCTAssertFalse(MeetingSearch.search("pricing", person: "Priya", memory: memory).isEmpty)
        XCTAssertTrue(MeetingSearch.search("pricing", person: "Zed", memory: memory).isEmpty)
    }

    func testTicketsAndStatusesSurviveTranscriptEdits() throws {
        var memory = MeetingMemory()
        let date = Date(timeIntervalSince1970: 0)
        var insights = firstMeeting()
        insights.actionItems.append(.init(id: "a2", text: "Draft the Pro tier launch email", owner: "Priya", at: 400))
        insights.actionItems.append(.init(id: "a3", text: "Ask legal about GST invoices", owner: nil, at: 500))
        memory.ingest(meetingID: "m1", title: "Pricing sync", date: date, invitees: invitees, insights: insights)
        let ticket = MeetingMemory.TicketRef(platform: .linear, key: "ENG-1", url: "https://linear.app/x/ENG-1")
        let legal = MeetingMemory.TicketRef(platform: .linear, key: "ENG-2", url: "https://linear.app/x/ENG-2")
        memory.attachTicket(ticket, to: "m1/a1")
        memory.setStatus(.resolved, for: "m1/a2")
        memory.attachTicket(legal, to: "m1/a3")

        // Re-summarizing alone keeps both.
        memory.ingest(meetingID: "m1", title: "Pricing sync", date: date, invitees: invitees, insights: insights)
        XCTAssertEqual(memory.items.first { $0.ref == "m1/a1" }?.ticket, ticket)
        XCTAssertEqual(memory.items.first { $0.ref == "m1/a2" }?.status, .resolved)

        // An edit removes the GST passage. Nothing the meeting said stays in memory, only fingerprints.
        memory.invalidate(meetingID: "m1")
        XCTAssertTrue(memory.items.isEmpty)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let saved = String(decoding: try encoder.encode(memory), as: UTF8.self)
        for word in ["Razorpay", "launch email", "GST", "legal"] { XCTAssertFalse(saved.contains(word), word) }

        // The regenerated items get new IDs and wording; a1's ID is reused for something unrelated.
        var regenerated = firstMeeting()
        regenerated.actionItems = [
            .init(id: "a1", text: "Book the offsite venue", owner: nil, at: 10),
            .init(id: "a7", text: "Check UPI autopay support with Razorpay", owner: "Shashank", at: 320),
            .init(id: "a8", text: "Draft the launch email for Pro tier", owner: "Priya", at: 400),
        ]
        memory.ingest(meetingID: "m1", title: "Pricing sync", date: date, invitees: invitees, insights: regenerated)
        XCTAssertNil(memory.items.first { $0.ref == "m1/a1" }?.ticket, "a reused ID doesn't inherit another item's ticket")
        XCTAssertEqual(memory.items.first { $0.ref == "m1/a1" }?.status, .open)
        XCTAssertEqual(memory.items.first { $0.ref == "m1/a7" }?.ticket, ticket)
        XCTAssertEqual(memory.items.first { $0.ref == "m1/a8" }?.status, .resolved)
        XCTAssertFalse(memory.items.contains { $0.ticket == legal }, "the removed action's ticket isn't attached elsewhere")
        XCTAssertTrue(memory.retained.isEmpty, "unmatched fingerprints are dropped once the meeting is regenerated")
    }

    func testSimilarButDifferentActionsStayOpen() {
        var memory = MeetingMemory()
        var insights = firstMeeting()
        let originals = ["Publish release 12", "Ask legal about GST invoices", "Approve the launch"]
        let replacements = ["Publish release 13", "Ask legal about VAT invoices", "Do not approve the launch"]
        for actions in [originals, replacements] {
            insights.actionItems = actions.enumerated().map { .init(id: String($0.offset), text: $0.element) }
            memory.ingest(meetingID: "m1", title: "Planning", date: Date(), invitees: [], insights: insights)
            if actions == originals {
                for index in originals.indices { memory.setStatus(.resolved, for: "m1/\(index)") }
                memory.invalidate(meetingID: "m1")
            }
        }
        XCTAssertEqual(memory.items.filter { $0.kind == .action }.map(\.status), [.open, .open, .open])
    }

    func testDeletingAMeetingForgetsRetainedItems() {
        var memory = MeetingMemory()
        memory.ingest(meetingID: "m1", title: "Pricing sync", date: Date(timeIntervalSince1970: 0), invitees: invitees, insights: firstMeeting())
        memory.setStatus(.resolved, for: "m1/a1")
        memory.invalidate(meetingID: "m1")
        XCTAssertEqual(memory.retained.count, 1)
        memory.remove(meetingID: "m1")
        XCTAssertTrue(memory.retained.isEmpty)
        memory.ingest(meetingID: "m1", title: "Pricing sync", date: Date(timeIntervalSince1970: 0), invitees: invitees, insights: firstMeeting())
        XCTAssertEqual(memory.items.first { $0.ref == "m1/a1" }?.status, .open)
    }

    /// Agents may number every list from 1, so an id alone doesn't identify an item.
    func testNamingAVoiceKeepsItemsThatShareAnID() throws {
        var insights = try MeetingInsights.parse("""
        {"topics":[{"id":"1","title":"Launch","start":0,"end":15}],
         "actionItems":[{"id":"1","text":"Send budget","ownerSpeakerId":"S1"}],
         "openQuestions":[{"id":"1","text":"Which bank?","raisedBy":"S1"}],
         "parkingLot":[{"id":"1","text":"Offsite"}]}
        """, transcript: sampleTranscript())
        insights.talkTime = [.init(speakerId: "S1", name: nil, seconds: 15, share: 1)]
        var memory = MeetingMemory()
        memory.ingest(meetingID: "m", title: "T", date: Date(), invitees: [], insights: insights.readable)
        insights.talkTime[0].name = "Priya"
        memory.refreshText(meetingID: "m", invitees: [], insights: insights.readable)
        XCTAssertEqual(memory.items.map(\.text), ["Send budget", "Which bank?", "Offsite"])
        XCTAssertEqual(memory.items.map(\.owner), ["Priya", "Priya", nil])
    }

    func testMemoryFromBeforeRetainedItemsStillLoads() throws {
        let memory = try JSONDecoder().decode(MeetingMemory.self, from: Data(#"{"items":[],"threads":[],"decisions":[]}"#.utf8))
        XCTAssertTrue(memory.retained.isEmpty)
    }

    func testStorePersists() throws {
        let store = MeetingMemoryStore(root: temporaryDirectory())
        try store.update { $0.ingest(meetingID: "m1", title: "T", date: Date(timeIntervalSince1970: 0), invitees: [], insights: firstMeeting()) }
        XCTAssertEqual(store.load().decisions.count, 1)
    }
}

final class ObsidianDecisionStoreTests: XCTestCase {
    func entry(_ decisions: [DecisionLogEntry.Item]) -> DecisionLogEntry {
        DecisionLogEntry(meetingID: "M-1", meetingTitle: "Q1 roadmap: sync", date: Date(timeIntervalSince1970: 1_765_000_000), attendees: ["Priya"], decisions: decisions)
    }

    func testWritesNoteAndLogAndKeepsUserEdits() throws {
        let vault = temporaryDirectory()
        var store = ObsidianDecisionStore(vault: vault)
        store.calendar.timeZone = TimeZone(identifier: "UTC")!
        let note = try store.log(entry([.init(text: "Ship in v0.7.1", topic: "Launch", at: 598, madeBy: ["Shashank"])]))
        XCTAssertEqual(note.lastPathComponent, "2025-12-06 Q1 roadmap sync.md")
        var text = try String(contentsOf: note, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("---\ntype: decisions"))
        XCTAssertTrue(text.contains("- **Ship in v0.7.1** — topic: Launch · by Shashank · [09:58](openscribe://meeting/M-1?t=598)"))
        // The user adds a note; re-logging replaces only OpenScribe's block.
        try (text + "\nMy own thoughts.\n").write(to: note, atomically: true, encoding: .utf8)
        try store.log(entry([.init(text: "Pro tier is 499", at: 1420)]))
        text = try String(contentsOf: note, encoding: .utf8)
        XCTAssertTrue(text.contains("My own thoughts."))
        XCTAssertTrue(text.contains("Pro tier is 499"))
        XCTAssertFalse(text.contains("Ship in v0.7.1"))
        let log = try String(contentsOf: store.logURL, encoding: .utf8)
        XCTAssertEqual(log.components(separatedBy: "openscribe:meeting:M-1:begin").count - 1, 1, "one block per meeting")
        XCTAssertTrue(log.contains("[[2025-12-06 Q1 roadmap sync]]"))
    }

    func testMissingVaultThrows() {
        XCTAssertThrowsError(try ObsidianDecisionStore(vault: URL(fileURLWithPath: "/nonexistent-vault-\(UUID())")).log(entry([])))
    }
}

final class EvidenceServerTests: XCTestCase {
    func testToolsAnswerOverJSONRPC() throws {
        var transcript = sampleTranscript()
        transcript.turns = [SpeakerTurn(speakerId: "S1", track: "system", start: 15, end: 30)]
        let context = InsightsContext(meetingTitle: "Sync", meetingDate: Date(), audioCues: [AudioCue(kind: .silence, start: 30, end: 45, value: 15)])
        let server = EvidenceServer(transcript: transcript, context: context, memory: MeetingMemory(), redactor: nil)
        let list = try XCTUnwrap(server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#))
        XCTAssertTrue(list.contains("transcript_window") && list.contains("search_meetings"))
        let window = try XCTUnwrap(server.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"transcript_window","arguments":{"start":16,"end":29}}}"#))
        XCTAssertTrue(window.contains("Samsung"))
        XCTAssertFalse(window.contains("Phone Link launch."))
        XCTAssertTrue(server.call("speaker_turns", arguments: ["start": 0, "end": 60]).text.contains("S1 (system)"))
        XCTAssertTrue(server.call("audio_cues", arguments: ["start": "00:20", "end": "01:00"]).text.contains("silence"))
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
    }
}

final class MeetingDeepLinkTests: XCTestCase {
    func testParsesAndBuildsLinks() throws {
        let id = "8F2C1A9E-3B4D-4E5F-9A0B-1C2D3E4F5A6B"
        let link = try XCTUnwrap(MeetingDeepLink(url: URL(string: "openscribe://meeting/\(id)?t=598")!))
        XCTAssertEqual(link, MeetingDeepLink(meetingID: id, time: 598))
        XCTAssertEqual(link.url.absoluteString, "openscribe://meeting/\(id)?t=598")
        XCTAssertNil(MeetingDeepLink(url: URL(string: "openscribe://meeting/\(id)")!)?.time)
        XCTAssertNil(MeetingDeepLink(url: URL(string: "openscribe://auth?token=x")!))
        XCTAssertNil(MeetingDeepLink(url: URL(string: "openscribe://meeting/..%2F..%2Fetc")!))
        XCTAssertEqual(MeetingDeepLink(url: URL(string: "openscribe://meeting/M-1?t=-5")!)?.time, 0)
    }
}

final class BriefScheduleTests: XCTestCase {
    func testDueOncePerEventInsideTheLeadWindow() {
        let now = Date(timeIntervalSince1970: 10_000)
        let events = [(id: "soon", start: now.addingTimeInterval(9 * 60)), (id: "later", start: now.addingTimeInterval(30 * 60)),
                      (id: "started", start: now.addingTimeInterval(-60))]
        XCTAssertEqual(BriefSchedule.due(events: events, leadMinutes: 10, now: now, prepared: []), ["soon"])
        XCTAssertTrue(BriefSchedule.due(events: events, leadMinutes: 10, now: now, prepared: ["soon"]).isEmpty)
        XCTAssertTrue(BriefSchedule.due(events: events, leadMinutes: 0, now: now, prepared: []).isEmpty, "0 turns briefs off")
    }
}
