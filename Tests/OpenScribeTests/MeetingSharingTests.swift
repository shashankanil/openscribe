import CryptoKit
import OpenScribeInsights
import XCTest
@testable import OpenScribe

final class MeetingSharingTests: XCTestCase {
    private var record: MeetingRecord {
        var meeting = MeetingRecord(title: "Design review", settings: AppSettings())
        meeting.editedSummary = "Publish on Friday."
        meeting.agentSummary = "Old summary"
        meeting.userNotes = "Personal comments"
        meeting.segments = [
            MeetingSegment(id: "mic.wav", track: "microphone", start: 3, duration: 4,
                           text: "Edited passage", rawText: "Original speech", edited: true),
            MeetingSegment(id: "deleted.wav", track: "system", start: 7, duration: 2,
                           text: "", rawText: "Deleted speech", edited: true)
        ]
        return meeting
    }

    func testOnlySelectedSectionsAndEditedTextLeaveTheRecord() throws {
        let defaults = MeetingShare.Selection()
        XCTAssertTrue(defaults.summary && defaults.transcript, "A share carries the summary and the transcript by default")
        XCTAssertFalse(defaults.notes || defaults.audio)
        let summary = MeetingShare(record, selection: .init(transcript: false))
        XCTAssertEqual(summary.summary, record.editedSummary)
        XCTAssertNil(summary.notes)
        XCTAssertNil(summary.transcript)
        XCTAssertNil(summary.passages)
        let all = MeetingShare(record, selection: .init(notes: true, transcript: true))
        XCTAssertTrue(all.markdown.contains("Personal comments"))
        XCTAssertTrue(all.markdown.contains("Edited passage"))
        let json = String(decoding: try JSONEncoder().encode(all), as: UTF8.self)
        for secret in ["Original speech", "Deleted speech", ".wav", "Old summary"] {
            XCTAssertFalse(json.contains(secret))
        }
        var cleared = record
        cleared.editedSummary = ""
        XCTAssertTrue(MeetingShare(cleared, selection: .init(transcript: false)).isEmpty)
    }

    func testPassagesNameSpeakersMergeTurnsAndSkipRemovedText() {
        var meeting = MeetingRecord(title: "Planning", settings: AppSettings())
        meeting.segments = [
            MeetingSegment(id: "a", track: "system", start: 0, duration: 2, text: "Morning."),
            MeetingSegment(id: "b", track: "system", start: 2.5, duration: 2, text: "Shall we start?"),
            MeetingSegment(id: "gone", track: "system", start: 5, duration: 1, text: " ", rawText: "Removed", edited: true),
            MeetingSegment(id: "c", track: "microphone", start: 6, duration: 2, text: "Yes."),
            MeetingSegment(id: "d", track: "system", start: 20, duration: 2, text: "Budget first."),
        ]
        var insights = MeetingInsights()
        insights.talkTime = [.init(speakerId: "S1", name: "Mira", seconds: 6, share: 0.75),
                             .init(speakerId: "M1", name: nil, seconds: 2, share: 0.25)]
        let share = MeetingShare(meeting, insights: insights, turns: [.init(speakerId: "S1", track: "system", start: 0, end: 22), .init(speakerId: "M1", track: "microphone", start: 6, end: 8)],
                                 selection: .init(summary: false))
        XCTAssertEqual(share.passages, [
            .init(start: 0, speaker: "Mira", text: "Morning. Shall we start?"),
            .init(start: 6, speaker: "You", text: "Yes."),
            .init(start: 20, speaker: "Mira", text: "Budget first."),
        ])
        let early = MeetingShare(meeting, voices: insights, turns: [.init(speakerId: "S1", track: "system", start: 0, end: 22)], selection: .init())
        XCTAssertEqual(early.passages?.first?.speaker, "Mira", "voices are named before there is a summary")
        XCTAssertNil(early.topics)
        XCTAssertEqual(share.transcript?.contains("Removed"), false)
        XCTAssertNil(share.topics, "Summary visuals only travel with the summary")
    }

    func testSummaryCarriesTheVisualsShownInTheApp() throws {
        var meeting = record
        meeting.duration = 600
        var insights = MeetingInsights()
        insights.talkTime = [.init(speakerId: "S1", name: "Mira", seconds: 400, share: 0.8),
                             .init(speakerId: "M1", name: nil, seconds: 100, share: 0.2)]
        insights.topics = [.init(id: "t1", title: "Launch", summary: "Dates agreed", start: 0, end: 300, sentiment: .agreement)]
        insights.actionItems = [.init(id: "a1", text: "Send the deck", ownerSpeakerId: nil, at: 120),
                                .init(id: "a2", text: "Book the room", owner: "S1")]
        insights.actionItems[0].owner = "M1"
        insights.decisions = [.init(id: "d1", text: "Ship Friday", at: 200, madeBy: ["S1", "Mira"])]
        insights.openQuestions = [.init(id: "q1", text: "Who signs off?", raisedBy: "S1", at: 250)]
        insights.keyQuote = .init(text: "Let's keep it small.", speaker: "S1", at: 90)
        let share = MeetingShare(meeting, insights: insights, completed: ["a1"], selection: .init())
        XCTAssertEqual(share.version, 2)
        XCTAssertEqual(share.durationSeconds, 600)
        XCTAssertEqual(share.topics, [.init(title: "Launch", start: 0, end: 300, sentiment: "agreement", summary: "Dates agreed")])
        XCTAssertEqual(share.talkTime?.map(\.name), ["Mira", "You"])
        XCTAssertEqual(share.talkTime?.last?.you, true)
        XCTAssertEqual(share.actionItems?.first, .init(text: "Send the deck", owner: "You", due: nil, at: 120, done: true))
        XCTAssertNil(share.actionItems?.last?.done)
        XCTAssertEqual(share.decisions?.first?.by, ["Mira"], "One person named two ways is listed once")
        XCTAssertEqual(share.openQuestions?.first?.by, "Mira")
        XCTAssertEqual(share.keyQuote, .init(text: "Let's keep it small.", speaker: "Mira", at: 90))
        // Older viewers ignore the new fields and still read the v1 ones.
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(share)) as? [String: Any]
        XCTAssertNotNil(json?["summary"]); XCTAssertNotNil(json?["transcript"]); XCTAssertNil(json?["audio"])
    }

    func testAudioSharesTheLinkKey() throws {
        var share = MeetingShare(record, selection: .init())
        share.audio = .init(type: "audio/mp4", bytes: 1234)
        let key = SymmetricKey(size: .bits256)
        let sealed = try share.seal(key: key)
        XCTAssertEqual(sealed.fragment, MeetingShare.fragment(for: key))
        let box = try AES.GCM.SealedBox(combined: XCTUnwrap(Data(base64Encoded: sealed.body)))
        let opened = try JSONDecoder().decode(MeetingShare.self, from: AES.GCM.open(box, using: key))
        XCTAssertEqual(opened.audio, .init(type: "audio/mp4", bytes: 1234))
        let clip = Data("synthetic audio".utf8)
        let audioBox = try XCTUnwrap(AES.GCM.seal(clip, using: key).combined)
        XCTAssertEqual(try AES.GCM.open(AES.GCM.SealedBox(combined: audioBox), using: key), clip)
    }

    func testLinkUsesNewKeyEveryTimeAndAuthenticatesContent() throws {
        let share = MeetingShare(record, selection: .init(transcript: true))
        let first = try share.seal()
        let second = try share.seal()
        XCTAssertNotEqual(first.fragment, second.fragment)
        XCTAssertNotEqual(first.body, second.body)
        XCTAssertEqual(first.fragment.count, 43)
        let key = try XCTUnwrap(Data(base64Encoded: first.fragment.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="))
        let box = try AES.GCM.SealedBox(combined: XCTUnwrap(Data(base64Encoded: first.body)))
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: key))
        XCTAssertEqual(try JSONDecoder().decode(MeetingShare.self, from: plain), share)
        XCTAssertThrowsError(try AES.GCM.open(box, using: SymmetricKey(size: .bits256)))
    }
}
