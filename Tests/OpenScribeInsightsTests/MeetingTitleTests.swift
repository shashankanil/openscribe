import XCTest
@testable import OpenScribeInsights

final class MeetingTitleSuggestionTests: XCTestCase {
    func testCleansModelNoise() {
        XCTAssertEqual(MeetingTitleSuggestion.clean("\"Phone Link launch and pricing.\""), "Phone Link launch and pricing")
        XCTAssertEqual(MeetingTitleSuggestion.clean("**Title:** Q3 hiring plan"), "Q3 hiring plan")
        XCTAssertEqual(MeetingTitleSuggestion.clean("# Roadmap review\nThis meeting covered…"), "Roadmap review")
        XCTAssertEqual(MeetingTitleSuggestion.clean("  Budget   approval  "), "Budget approval")
    }

    func testRejectsGenericEmptyAndRedacted() {
        for bad in [nil, "", "   ", "Meeting", "Sync.", "Untitled meeting", "—", "123", "Call with [phone 1]", "Follow up on [custom 2] deal"] {
            XCTAssertNil(MeetingTitleSuggestion.clean(bad), bad ?? "nil")
        }
    }

    func testKeepsTitlesShortAtWordBoundaries() throws {
        let long = "Detailed review of the quarterly marketing budget and the hiring plan for the new design team"
        let title = try XCTUnwrap(MeetingTitleSuggestion.clean(long))
        XCTAssertLessThanOrEqual(title.count, MeetingTitleSuggestion.maxLength)
        XCTAssertLessThanOrEqual(title.split(separator: " ").count, MeetingTitleSuggestion.maxWords)
        XCTAssertTrue(long.hasPrefix(title), title)
        XCTAssertFalse(["and", "the", "of", "for"].contains(title.split(separator: " ").last.map { $0.lowercased() } ?? ""), title)
    }

    func testParsedFromReplyAndAskedForInPrompt() throws {
        let reply = sampleReply.replacingOccurrences(of: "\"language\"", with: "\"title\": \"Phone Link launch timing.\", \"language\"")
        XCTAssertNotEqual(reply, sampleReply, "fixture must contain a language key")
        let insights = try MeetingInsights.parse(reply, transcript: sampleTranscript())
        XCTAssertEqual(insights.suggestedTitle, "Phone Link launch timing")
        XCTAssertNil(try MeetingInsights.parse(sampleReply, transcript: sampleTranscript()).suggestedTitle)

        let context = InsightsContext(meetingTitle: "Meeting", meetingDate: Date(), speakers: [], invitees: [], carriedOver: [],
                                      topicCandidates: [], audioCues: [], connectedPlatforms: [])
        let prompt = InsightsPrompt.instructions(context: context, evidenceToolsAvailable: false)
        XCTAssertTrue(prompt.contains("\"title\":"))
        XCTAssertTrue(prompt.contains("in sentence case, without hidden values"))
    }

    func testOldInsightsWithoutTitleStillDecode() throws {
        var insights = MeetingInsights()
        insights.suggestedTitle = nil
        let data = try JSONEncoder().encode(insights)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("suggestedTitle"))
        XCTAssertNil(try JSONDecoder().decode(MeetingInsights.self, from: data).suggestedTitle)
    }
}
