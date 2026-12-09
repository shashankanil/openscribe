import XCTest
@testable import OpenScribe

/// Without headphones the microphone hears the speakers; the other side's words must appear once,
/// and nothing the user said may be lost.
final class MeetingEchoTests: XCTestCase {
    private func segment(_ track: String, _ start: TimeInterval, _ text: String, duration: TimeInterval = 15) -> MeetingSegment {
        MeetingSegment(id: "\(track)/chunk-\(Int(start)).wav", track: track, start: start, duration: duration, text: text)
    }

    /// About 25 seconds of the other side talking: enough to judge whether the speakers echo.
    private let update = "So the quarterly numbers look good overall, revenue is up eight percent, and we should ship the release on Friday if QA signs off. Marketing has the launch post ready and support has updated the help center articles for the new billing page. The mobile team still needs two days for the offline mode, so that part goes out the following week with its own announcement."

    func testSpeakerEchoIsRemovedAndTheUsersOwnWordsStay() {
        let system = segment("system", 0, update)
        let mic = segment("microphone", 1, update.lowercased() + " Sounds great, I'll prepare the notes tonight.")
        let cleaned = MeetingEcho.clean([system, mic])
        XCTAssertEqual(cleaned[0], system)
        XCTAssertEqual(cleaned[1].text, "Sounds great, I'll prepare the notes tonight.")
        XCTAssertEqual(cleaned[1].rawText, mic.text)
    }

    func testEchoHeardDifferentlyStillDropsOut() {
        // One word in five recognized differently through the room, scattered as independent recognitions do.
        let heard = update.split(separator: " ").enumerated().map { ($0.offset * 7) % 10 < 2 ? "uh" : String($0.element) }.joined(separator: " ")
        let cleaned = MeetingEcho.clean([segment("system", 10, update), segment("microphone", 12, heard)])
        // Only the misheard first word is left: a lone unmatched word always stays, as it could be a "No."
        XCTAssertEqual(cleaned[1].text, "uh")
        XCTAssertEqual(cleaned[1].rawText, heard)
    }

    func testRepliesRightNextToEchoAreKept() {
        // The other side asks, keeps talking, and the user answers in the same section.
        let system = segment("system", 0, update + " So can we ship it on Friday? Great, then I will tell the team this afternoon.")
        let asked = update + " so can we ship it on friday?"
        for reply in ["Yes, definitely.", "No.", "No, we need another week."] {
            let mic = segment("microphone", 0, asked + " " + reply)
            XCTAssertEqual(MeetingEcho.clean([system, mic])[1].text, reply)
        }
        let thanks = segment("microphone", 15, "Thank you.")
        XCTAssertEqual(MeetingEcho.clean([system, segment("microphone", 0, asked), thanks])[2].text, "Thank you.")
    }

    func testInterjectionsSpokenOverTheEchoAreKept() {
        let system = segment("system", 0, update)
        let heard = update.replacingOccurrences(of: "on Friday if QA", with: "on Friday no, Thursday. if QA")
            .replacingOccurrences(of: "ready and support", with: "ready Wait a second. and support")
        XCTAssertEqual(MeetingEcho.clean([system, segment("microphone", 0, heard)])[1].text, "no, Thursday. Wait a second.")
    }

    func testLongRepeatAfterSwitchingToHeadphonesIsKept() {
        // Speakers first (echo), then headphones: the user restates a dozen of the other side's words.
        let later = segment("system", 30, "Next topic is hiring. We have three open roles and the design lead position has been open the longest, so that one is the priority for this quarter, and the backend roles can wait until the budget review in March.")
        let mine = segment("microphone", 30, "Right, so the design lead position has been open the longest, so we hire for it first. Makes sense.")
        let cleaned = MeetingEcho.clean([segment("system", 0, update), segment("microphone", 0, update), later, mine])
        XCTAssertEqual(cleaned[3].text, mine.text)
    }

    func testRepeatingTheOtherSideBackIsNotEcho() {
        // With headphones there's no echo; the user simply repeats a phrase in their answer.
        let system = [
            segment("system", 0, "Thanks for joining. We need the report by the end of next week, can you do that? Also, the client asked about pricing tiers and whether annual plans get a discount."),
            segment("system", 15, "They want three options, and the enterprise one should include the onboarding package and priority support for the first year, plus a dedicated contact."),
            segment("system", 30, "Legal will review the contract terms once we send the draft, and finance wants the revenue forecast updated before the board meeting on the twelfth."),
        ]
        let mic = segment("microphone", 8, "Sure, I can get the report by the end of next week, no problem.")
        let cleaned = MeetingEcho.clean(system + [mic])
        XCTAssertEqual(cleaned[3].text, mic.text)
        XCTAssertNil(cleaned[3].rawText)
    }

    func testSectionWithoutEchoIsLeftAloneWhenTheMeetingHadSome() {
        // Speakers first (echo), then headphones: the later section repeats a phrase but has no echo.
        let first = segment("system", 0, update)
        let echo = segment("microphone", 0, update)
        let later = segment("system", 30, "Next topic is hiring. We have three open roles and the design lead position has been open the longest, so that one is the priority for this quarter.")
        let mine = segment("microphone", 30, "Agreed, the design lead position has been open too long.")
        let cleaned = MeetingEcho.clean([first, echo, later, mine])
        XCTAssertEqual(cleaned[1].text, "")
        XCTAssertEqual(cleaned[3].text, mine.text)
    }

    func testCleaningAgainAfterMoreSystemAudioArrivesStartsFromTheOriginal() {
        let mic = segment("microphone", 14, update + " Before that, a quick update from my side on hiring.")
        let first = MeetingEcho.clean([mic])
        XCTAssertEqual(first[0].text, mic.text)
        XCTAssertNil(first[0].rawText)
        let system = segment("system", 15, update)
        let second = MeetingEcho.clean(first + [system], around: system)
        XCTAssertEqual(second[0].text, "Before that, a quick update from my side on hiring.")
        XCTAssertEqual(second[0].rawText, mic.text)
        XCTAssertEqual(MeetingEcho.clean(second), second)
    }

    func testCleaningAfterEachSectionStaysFastInLongMeetings() {
        // Two hours of 15-second sections on both tracks, with speaker echo throughout.
        var segments: [MeetingSegment] = []
        for index in 0..<480 {
            let start = TimeInterval(index * 15)
            let text = (0..<40).map { "word\((index * 40 + $0) % 997)" }.joined(separator: " ")
            segments.append(segment("system", start, text))
            segments.append(segment("microphone", start + 3, text))
        }
        let changed = segments[segments.count - 1]
        let began = Date()
        let cleaned = MeetingEcho.clean(segments, around: changed)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.0)
        XCTAssertEqual(cleaned.last?.text, "")
    }

    func testIndicVowelSignsKeepWordsApart() {
        XCTAssertNotEqual(MeetingEcho.normalize("का"), MeetingEcho.normalize("की"))
        XCTAssertEqual(MeetingEcho.normalize("Report,"), MeetingEcho.normalize("report"))
    }
}
