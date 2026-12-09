import XCTest
@testable import OpenScribe

/// Without headphones the microphone hears the speakers; the other side's words must appear once.
final class MeetingEchoTests: XCTestCase {
    private func segment(_ track: String, _ start: TimeInterval, _ text: String, duration: TimeInterval = 15) -> MeetingSegment {
        MeetingSegment(id: "\(track)/chunk-\(Int(start)).wav", track: track, start: start, duration: duration, text: text)
    }

    func testEchoOfTheOtherSideIsRemovedFromTheMicrophone() throws {
        let system = segment("system", 0, "So the quarterly numbers look good, and we should ship the release on Friday.")
        let mic = segment("microphone", 1, "the quarterly numbers look good and we should ship the release on friday. Sounds great, I'll prepare the notes tonight.")
        let cleaned = MeetingEcho.clean([system, mic])
        XCTAssertEqual(cleaned[0], system)
        XCTAssertEqual(cleaned[1].text, "Sounds great, I'll prepare the notes tonight.")
        XCTAssertEqual(cleaned[1].rawText, mic.text)
    }

    func testPureEchoSectionDropsOutAndSmallRecognitionDifferencesStillMatch() {
        let system = segment("system", 10, "Can everyone see my screen? This is the dashboard for last week's traffic numbers.")
        // The echo is heard a little differently ("dash board", "traffic's").
        let mic = segment("microphone", 12, "can everyone see my screen this is the dash board for last week's traffic numbers")
        XCTAssertEqual(MeetingEcho.clean([system, mic])[1].text, "")
    }

    func testTheUsersOwnWordsStayEvenWhenTheyShareShortPhrases() {
        let system = segment("system", 0, "I think so too. Let's move on to the hiring plan.")
        let mic = segment("microphone", 0, "I think so, but the budget for the hiring plan isn't approved yet.")
        XCTAssertEqual(MeetingEcho.clean([system, mic])[1].text, mic.text)
        XCTAssertNil(MeetingEcho.clean([system, mic])[1].rawText)
    }

    func testOnlySystemAudioFromAroundTheSameTimeCounts() {
        let system = segment("system", 0, "We agreed to move the launch to the second week of March.")
        let later = segment("microphone", 120, "So to recap, we agreed to move the launch to the second week of March.")
        XCTAssertEqual(MeetingEcho.clean([system, later])[1].text, later.text)
    }

    func testCleaningAgainAfterMoreSystemAudioArrivesStartsFromTheOriginal() {
        let mic = segment("microphone", 14, "okay let's look at the roadmap. Before that, a quick update from my side on hiring.")
        let first = MeetingEcho.clean([mic, segment("system", 0, "Unrelated chatter about the weather today in the office.")])
        XCTAssertEqual(first[0].text, mic.text)
        let second = MeetingEcho.clean(first + [segment("system", 15, "Okay, let's look at the roadmap.")])
        XCTAssertEqual(second[0].text, "Before that, a quick update from my side on hiring.")
        XCTAssertEqual(second[0].rawText, mic.text)
    }
}
