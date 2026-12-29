import OpenScribeContext
@testable import OpenScribeInsights
import XCTest

final class SummaryFormatTests: XCTestCase {
    private let reply = """
    {"overview": "{S1} moves to 50% on Monday. {S9} agreed.", "overviewHighlight": "moves to 50% on Monday",
     "speakers": [{"speakerId": "{S1}", "name": "Priya", "confidence": 0.8, "evidence": "Addressed by name"}],
     "groupBy": "project", "groups": [{"id": "g1", "title": "Checkout", "update": "{S1} has it at 20%."}, {"id": "g2", "title": "Unused"}],
     "topics": [{"id": "t1", "groupId": "g1", "title": "Rollout", "shortTitle": "Rollout", "line": "{S1} raises it to 50%.",
                 "points": [{"text": "Errors stayed under 1%", "at": "00:20"}, "A plain point"], "summary": "Text", "start": "00:00", "end": "00:40"},
                {"id": "t2", "groupId": "nope", "title": "Chat", "start": "00:40", "end": "01:00", "sideDiscussion": true}],
     "decisions": [{"id": "d1", "text": "Go to 50%", "topicId": "t1", "madeBy": ["S1", "M1"], "condition": "Errors stay under 1%"}],
     "actionItems": [{"id": "a1", "text": "Raise the limit", "owner": "Priya", "ownerSpeakerId": "S1"}, {"id": "a2", "text": "Call the bank", "owner": "Rohit"}],
     "blockers": [{"id": "b1", "text": "{S2} waits for the bank", "topicId": "t1", "at": "00:30", "segmentIds": ["a/system/chunk-00001.wav", "bogus"]}],
     "openQuestions": [{"text": "Refunds?", "raisedBy": "S2"}]}
    """

    private func parsed() throws -> MeetingInsights {
        var insights = try MeetingInsights.parse(reply, transcript: sampleTranscript())
        insights.talkTime = [.init(speakerId: "M1", name: "Shashank", seconds: 30, share: 0.5), .init(speakerId: "S1", name: nil, seconds: 20, share: 0.3),
                             .init(speakerId: "S2", name: nil, seconds: 10, share: 0.2)]
        return insights
    }

    func testReadsGroupsLinesPointsAndBlockers() throws {
        let insights = try parsed()
        XCTAssertEqual(insights.schemaVersion, 2)
        XCTAssertEqual(insights.groups?.map(\.title), ["Checkout"], "groups without topics are dropped")
        XCTAssertEqual(insights.topics.map(\.groupId), ["g1", nil])
        XCTAssertEqual(insights.topics[0].points, [.init(text: "Errors stayed under 1%", at: 20), .init(text: "A plain point")])
        XCTAssertEqual(insights.topics[1].sideDiscussion, true)
        XCTAssertEqual(insights.decisions[0].condition, "Errors stay under 1%")
        XCTAssertEqual(insights.blockers?.first?.segmentIds, ["a/system/chunk-00001.wav"])
        XCTAssertEqual(insights.overviewHighlight, "moves to 50% on Monday")
    }

    func testGuessedNamesStayGuessesUntilAccepted() throws {
        var insights = try parsed()
        XCTAssertEqual(insights.guesses.map(\.name), ["Priya"])
        var text = insights.readable
        XCTAssertEqual(text.overview, "Speaker 1 moves to 50% on Monday. S9 agreed.")
        XCTAssertEqual(text.groups?[0].update, "Speaker 1 has it at 20%.")
        XCTAssertEqual(text.actionItems.map(\.owner), ["Speaker 1", "Rohit"])
        XCTAssertEqual(text.decisions[0].madeBy, ["Speaker 1", "Shashank"])
        XCTAssertEqual(text.blockers?[0].text, "Speaker 2 waits for the bank")
        XCTAssertEqual(text.openQuestions[0].raisedBy, "Speaker 2")
        XCTAssertEqual(text.speakers, insights.speakers)

        insights.talkTime[1].name = "Priya"
        text = insights.readable
        XCTAssertTrue(insights.guesses.isEmpty)
        XCTAssertEqual(text.overview, "Priya moves to 50% on Monday. S9 agreed.")
        XCTAssertEqual(text.actionItems[0].owner, "Priya")
    }

    func testOnlyExplicitOwnerIDsFollowSpeakerCorrections() throws {
        let json = """
        {"speakers":[{"speakerId":"S1","name":"Anna"}],
         "topics":[{"title":"Launch","start":0,"end":15}],
         "actionItems":[{"text":"Send budget","owner":"Anna","ownerSpeakerId":null},
                        {"text":"File report","owner":null,"ownerSpeakerId":"S1"},
                        {"text":"Review","owner":null,"ownerSpeakerId":null},
                        {"text":"Ship","owner":"Anna","owner_speaker_id":"S1"}]}
        """
        var summary = try MeetingInsights.parse(json, transcript: sampleTranscript())
        summary.talkTime = [.init(speakerId: "S1", name: nil, seconds: 15, share: 1)]
        XCTAssertEqual(summary.actionItems.map(\.ownerSpeakerId), [nil, "S1", nil, "S1"])
        XCTAssertEqual(summary.readable.actionItems.map(\.owner), ["Anna", "Speaker 1", nil, "Speaker 1"])
        summary.talkTime[0].name = "Sarah"
        XCTAssertEqual(summary.readable.actionItems.map(\.owner), ["Anna", "Sarah", nil, "Sarah"])
    }

    func testSharedMicrophoneNamesNobodyByItself() {
        func names(_ microphones: [String]) -> [String?] {
            var transcript = sampleTranscript()
            transcript.turns = microphones.enumerated().map { .init(speakerId: $1, track: "microphone", start: Double($0) * 10, end: Double($0) * 10 + 9) }
            let context = InsightsContext(meetingTitle: "", meetingDate: Date(), userName: "Shashank",
                                          speakers: microphones.map { .init(id: $0, track: "microphone", isUser: $0 == "M1") })
            let job = SummaryJobInput(meetingID: "m", workspace: .init(meetingDirectory: URL(fileURLWithPath: "/")), transcript: transcript, context: context)
            return SummaryCoordinator.finalize(MeetingInsights(), job: job, harness: "", now: Date()).talkTime.sorted { $0.speakerId < $1.speakerId }.map(\.name)
        }
        XCTAssertEqual(names(["M1"]), ["Shashank"])
        XCTAssertEqual(names(["M1", "M2"]), [nil, nil])
    }

    func testLabelsNumberMicrophoneVoicesAfterTheOthers() {
        XCTAssertEqual(SpeakerText.labels([("S1", nil), ("S3", "Dana"), ("M1", nil)]), ["S1": "Speaker 1", "S3": "Dana", "M1": "You"])
        XCTAssertEqual(SpeakerText.labels([("S2", nil), ("M1", nil), ("M2", nil)]), ["S2": "Speaker 2", "M1": "Speaker 3", "M2": "Speaker 4"])
    }

    func testVersionOneIsLeftAlone() throws {
        var old = try parsed()
        old.schemaVersion = 1
        XCTAssertEqual(old.readable, old)
        XCTAssertTrue(old.guesses.isEmpty)
    }

    func testRepairNamesTheProblem() throws {
        XCTAssertThrowsError(try MeetingInsights.parse(#"{"topics": [}"#, transcript: sampleTranscript())) { error in
            guard case InsightsParseError.invalidJSON = error, case .text(let text)? = InsightsPrompt.repair(error: error).first else { return XCTFail("\(error)") }
            XCTAssertTrue(text.contains("not valid JSON: "))
        }
    }
}
