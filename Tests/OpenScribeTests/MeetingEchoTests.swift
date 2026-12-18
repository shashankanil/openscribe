import AVFoundation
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
        let heard = update.split(separator: " ").enumerated().map { ($0.offset * 37) % 100 < 20 ? "uh" : String($0.element) }.joined(separator: " ")
        let cleaned = MeetingEcho.clean([segment("system", 10, update), segment("microphone", 10, heard)])
        // Only misheard fragments at the edges can be left: a lone unmatched word stays, as it could be a "No."
        XCTAssertTrue(cleaned[1].text.split(separator: " ").allSatisfy { $0 == "uh" }, cleaned[1].text)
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

    func testInterjectionNextToAMisheardEchoWordIsKept() {
        let heard = update.replacingOccurrences(of: "on Friday if QA", with: "on Fridya no, Thursday. if QA")
        XCTAssertEqual(MeetingEcho.clean([segment("system", 0, update), segment("microphone", 0, heard)])[1].text, "Fridya no, Thursday.")
    }

    func testSeveralMisheardEchoWordsInARowDropOut() {
        for (said, heard) in [("on Friday if", "uh uh"), ("on Friday if QA", "uh uh uh"), ("Friday if", "fry day iff")] {
            let mic = update.replacingOccurrences(of: said, with: heard)
            XCTAssertEqual(MeetingEcho.clean([segment("system", 0, update), segment("microphone", 0, mic)])[1].text, "", heard)
        }
    }

    func testRepeatsOfAShortOrPartlyOverlappingTurnAreKept() {
        let echo = [segment("system", 0, update), segment("microphone", 0, update)]
        // Their whole turn during this section is one short sentence, which the user repeats.
        let short = segment("system", 30, "Let's make the design lead position the priority this quarter.")
        let repeated = segment("microphone", 30, "Okay, the design lead position the priority this quarter, got it.")
        XCTAssertEqual(MeetingEcho.clean(echo + [short, repeated])[3].text, repeated.text)
        // Their long turn ends early in this section; the user restates part of it afterwards.
        let turn = segment("system", 30, "Next topic is hiring. We have three open roles and the design lead position has been open the longest, so that one is the priority for this quarter, and the backend roles can wait until the budget review in March.")
        let reply = segment("microphone", 40, "Right, the design lead position has been open the longest, so let's start there.")
        XCTAssertEqual(MeetingEcho.clean(echo + [turn, reply])[3].text, reply.text)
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

    func testShortMeetingOnSpeakersIsCleaned() {
        // Twenty seconds of the other side through the speakers: too little talk for the old evidence bar.
        let first = "Thanks for jumping on, quick one today. The demo build is ready and I shared the link in the channel this morning."
        let second = "Can you check the login flow on your phone before lunch and tell me if anything looks off?"
        let mic = segment("microphone", 0, first + " " + second + " Sure, I'll look at it now.", duration: 23)
        let cleaned = MeetingEcho.clean([segment("system", 0, first), segment("system", 15, second, duration: 8), mic])
        XCTAssertEqual(cleaned[2].text, "Sure, I'll look at it now.")
    }

    func testShortQuestionIsRemovedWhenTheMicrophoneHearsTheSpeakers() {
        let segments = [segment("system", 0, update), segment("microphone", 0, update),
                        segment("system", 30, "Got it. What was the volume of the chats?"),
                        segment("microphone", 30, "What was the volume of the chats? We have reached a million users now.")]
        // On text alone a short turn proves nothing: the user may be repeating the question.
        XCTAssertEqual(MeetingEcho.clean(segments)[3].text, segments[3].text)
        let heard = MeetingEcho.clean(segments, bleed: { $0.track == "microphone" ? 0.8 : nil })
        XCTAssertEqual(heard[3].text, "We have reached a million users now.")
        XCTAssertEqual(heard[3].rawText, segments[3].text)
        // Headphones: the audio shows nothing, so the repeat stays.
        XCTAssertEqual(MeetingEcho.clean(segments, bleed: { _ in 0.1 })[3].text, segments[3].text)
    }

    func testSpeakerBleedTellsSpeakersFromHeadphones() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-bleed-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rate = 16_000.0, count = Int(rate * 15)
        var generator = SystemRandomNumberGenerator()
        // Speech-like sound: noise whose loudness changes every syllable, in turns. The other side talks
        // in the first, third and fifth stretches; the user in between.
        let turns: [ClosedRange<Double>] = [0...3, 5...9, 11...15]
        func voice(other: Bool) -> [Float] {
            var loudness: Float = 0
            return (0..<count).map { index in
                let time = Double(index) / rate
                let talking = turns.contains { $0.contains(time) } == other
                if index % 800 == 0 { loudness = Float.random(in: 0.05...1, using: &generator) }
                return talking ? loudness * Float.random(in: -0.4...0.4, using: &generator) : 0
            }
        }
        func write(_ samples: [Float], _ name: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = AVAudioFrameCount(samples.count)
            for index in samples.indices { buffer.floatChannelData![0][index] = samples[index] }
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            return url
        }
        let other = voice(other: true), user = voice(other: false)
        let delay = Int(rate * 0.03)
        let speakers = (0..<count).map { index in user[index] * 0.6 + (index >= delay ? other[index - delay] * 0.3 : 0) + Float.random(in: -0.01...0.01, using: &generator) }
        let headphones = (0..<count).map { index in user[index] * 0.6 + Float.random(in: -0.01...0.01, using: &generator) }
        let system = [SpeakerBleed.Track(url: try write(other, "system.wav"), start: 0)]
        let heard = try XCTUnwrap(SpeakerBleed.score(microphone: .init(url: try write(speakers, "speakers.wav"), start: 0), system: system))
        let quiet = try XCTUnwrap(SpeakerBleed.score(microphone: .init(url: try write(headphones, "headphones.wav"), start: 0), system: system))
        XCTAssertGreaterThanOrEqual(heard, SpeakerBleed.audible)
        XCTAssertLessThan(quiet, 0.3)
    }

    func testIndicVowelSignsKeepWordsApart() {
        XCTAssertNotEqual(MeetingEcho.normalize("का"), MeetingEcho.normalize("की"))
        XCTAssertEqual(MeetingEcho.normalize("Report,"), MeetingEcho.normalize("report"))
    }
}
