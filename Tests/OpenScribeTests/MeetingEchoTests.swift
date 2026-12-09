import XCTest
@testable import OpenScribe

/// Without headphones the microphone hears the speakers; the other side's words must appear once,
/// and nothing the user said may be lost.
final class MeetingEchoTests: XCTestCase {
    private func segment(_ track: String, _ start: TimeInterval, _ text: String, duration: TimeInterval = 15) -> MeetingSegment {
        MeetingSegment(id: "\(track)/chunk-\(Int(start)).wav", track: track, start: start, duration: duration, text: text)
    }

    private let update = "So the quarterly numbers look good overall, revenue is up eight percent, and we should ship the release on Friday if QA signs off. Marketing has the launch post ready and support has updated the help center articles for the new billing page."

    func testSpeakerEchoIsRemovedAndTheUsersOwnWordsStay() {
        let system = segment("system", 0, update)
        let mic = segment("microphone", 1, update.lowercased() + " Sounds great, I'll prepare the notes tonight.")
        let cleaned = MeetingEcho.clean([system, mic])
        XCTAssertEqual(cleaned[0], system)
        XCTAssertEqual(cleaned[1].text, "Sounds great, I'll prepare the notes tonight.")
        XCTAssertEqual(cleaned[1].rawText, mic.text)
    }

    func testEchoHeardDifferentlyStillDropsOut() {
        // One word in five recognized differently through the room, as independent recognitions do.
        let words = update.split(separator: " ").map(String.init)
        let heard = words.enumerated().map { $0.offset % 5 == 2 ? "uh" : $0.element }.joined(separator: " ")
        let cleaned = MeetingEcho.clean([segment("system", 10, update), segment("microphone", 12, heard)])
        XCTAssertEqual(cleaned[1].rawText, heard)
        XCTAssertEqual(cleaned[1].text, "")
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

    func testShortRepliesAreKeptEvenAmidEcho() {
        let system = segment("system", 0, update + " So can we ship it on Friday?")
        let reply = segment("microphone", 0, update + " so can we ship it on friday? Yes, definitely.")
        let thanks = segment("microphone", 15, "Thank you.")
        let cleaned = MeetingEcho.clean([system, reply, thanks])
        XCTAssertEqual(cleaned[1].text, "Yes, definitely.")
        XCTAssertEqual(cleaned[2].text, "Thank you.")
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
