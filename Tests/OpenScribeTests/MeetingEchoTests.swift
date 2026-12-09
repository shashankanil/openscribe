import XCTest
@testable import OpenScribe

/// Without headphones the microphone hears the speakers; the other side's words must appear once,
/// and nothing the user said may be lost.
final class MeetingEchoTests: XCTestCase {
    private func segment(_ track: String, _ start: TimeInterval, _ text: String, duration: TimeInterval = 15) -> MeetingSegment {
        MeetingSegment(id: "\(track)/chunk-\(Int(start)).wav", track: track, start: start, duration: duration, text: text)
    }

    private let update = "So the quarterly numbers look good overall, revenue is up eight percent, and we should ship the release on Friday if QA signs off."

    func testSpeakerEchoIsRemovedAndTheUsersOwnWordsStay() {
        let system = segment("system", 0, update)
        let mic = segment("microphone", 1, "the quarterly numbers look good overall revenue is up eight percent and we should ship the release on friday if qa signs off. Sounds great, I'll prepare the notes tonight.")
        let cleaned = MeetingEcho.clean([system, mic])
        XCTAssertEqual(cleaned[0], system)
        XCTAssertEqual(cleaned[1].text, "Sounds great, I'll prepare the notes tonight.")
        XCTAssertEqual(cleaned[1].rawText, mic.text)
    }

    func testPureEchoDropsOutEvenWhenHeardSlightlyDifferently() {
        let system = segment("system", 10, "Can everyone see my screen? This is the dashboard for last week's traffic numbers, broken down by region and by device type.")
        let mic = segment("microphone", 12, "can everyone see my screen this is the dash board for last week's traffic numbers broken down by region and by device type")
        XCTAssertEqual(MeetingEcho.clean([system, mic])[1].text, "")
    }

    func testRepeatingTheOtherSideBackIsNotEcho() {
        // With headphones there's no echo; the user simply repeats a phrase in their answer.
        let system = [
            segment("system", 0, "Thanks for joining. We need the report by the end of next week, can you do that? Also, the client asked about pricing tiers."),
            segment("system", 15, "They want three options, and the enterprise one should include the onboarding package and priority support for the first year."),
        ]
        let mic = segment("microphone", 8, "Sure, I can get the report by the end of next week, no problem.")
        let cleaned = MeetingEcho.clean(system + [mic])
        XCTAssertEqual(cleaned[2].text, mic.text)
        XCTAssertNil(cleaned[2].rawText)
    }

    func testShortRemarksAreKeptEvenAmidEcho() {
        let system = segment("system", 0, update + " Okay great, thank you so much everyone.")
        let echo = segment("microphone", 0, update)
        let thanks = segment("microphone", 15, "Thank you.")
        let cleaned = MeetingEcho.clean([system, echo, thanks])
        XCTAssertEqual(cleaned[1].text, "")
        XCTAssertEqual(cleaned[2].text, "Thank you.")
    }

    func testCleaningAgainAfterMoreSystemAudioArrivesStartsFromTheOriginal() {
        let mic = segment("microphone", 14, update + " Before that, a quick update from my side on hiring.")
        let first = MeetingEcho.clean([mic])
        XCTAssertEqual(first[0].text, mic.text)
        XCTAssertNil(first[0].rawText)
        let second = MeetingEcho.clean(first + [segment("system", 15, update)])
        XCTAssertEqual(second[0].text, "Before that, a quick update from my side on hiring.")
        XCTAssertEqual(second[0].rawText, mic.text)
        XCTAssertEqual(MeetingEcho.clean(second), second)
    }
}

extension MeetingEchoTests {
    func testIndicVowelSignsKeepWordsApart() {
        XCTAssertNotEqual(MeetingEcho.normalize("का"), MeetingEcho.normalize("की"))
        XCTAssertEqual(MeetingEcho.normalize("Report,"), MeetingEcho.normalize("report"))
    }
}
