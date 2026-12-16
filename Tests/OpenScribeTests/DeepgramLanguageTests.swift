import XCTest
@testable import OpenScribe

final class DeepgramLanguageTests: XCTestCase {
    private func zone(_ identifier: String) -> TimeZone { TimeZone(identifier: identifier)! }

    func testTimeZonePicksAnEnglishVariant() {
        XCTAssertEqual(EnglishVariant.forTimeZone("Asia/Kolkata"), .indian)
        XCTAssertEqual(EnglishVariant.forTimeZone("Asia/Calcutta"), .indian)
        XCTAssertEqual(EnglishVariant.forTimeZone("Europe/London"), .british)
        XCTAssertEqual(EnglishVariant.forTimeZone("Australia/Sydney"), .australian)
        XCTAssertEqual(EnglishVariant.forTimeZone("Pacific/Auckland"), .newZealand)
        XCTAssertEqual(EnglishVariant.forTimeZone("America/Los_Angeles"), .american)
        XCTAssertNil(EnglishVariant.forTimeZone("Europe/Berlin"))
    }

    func testCodesStayWithinWhatEachModelAccepts() {
        let india = zone("Asia/Kolkata")
        XCTAssertEqual(DeepgramLanguage.code(model: "nova-3", preference: "", timeZone: india), "en-IN")
        XCTAssertEqual(DeepgramLanguage.code(model: " Nova-2-General ", preference: "", timeZone: india), "en-IN")
        // A saved choice wins over the time zone.
        XCTAssertEqual(DeepgramLanguage.code(model: "nova-3", preference: "en-GB", timeZone: india), "en-GB")
        // Specialized nova-2 models accept only American English; anything else falls back to the default.
        XCTAssertNil(DeepgramLanguage.code(model: "nova-2-meeting", preference: "", timeZone: india))
        XCTAssertEqual(DeepgramLanguage.code(model: "nova-2-meeting", preference: "en-US", timeZone: india), "en-US")
        // Unknown models and unmatched time zones send nothing, as before.
        XCTAssertNil(DeepgramLanguage.code(model: "whisper-large", preference: "en-IN", timeZone: india))
        XCTAssertNil(DeepgramLanguage.code(model: "nova-3", preference: "", timeZone: zone("Europe/Berlin")))
        XCTAssertNil(DeepgramLanguage.code(model: "nova-3", preference: "fr", timeZone: zone("Europe/Berlin")))
    }

    func testStreamingRequestCarriesTheLanguage() throws {
        var settings = AppSettings()
        settings.speechProvider = .deepgram; settings.speechBaseURL = SpeechProvider.deepgram.defaultBaseURL
        settings.speechModel = "nova-3"; settings.speechEnglishVariant = "en-IN"
        let capability = try XCTUnwrap(StreamingCapability.resolve(settings))
        let query = URLComponents(url: try XCTUnwrap(capability.request(apiKey: "k").url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first { $0.name == "language" }?.value, "en-IN")

        settings.speechModel = "nova-2-meeting"
        let meeting = try XCTUnwrap(StreamingCapability.resolve(settings))
        let meetingQuery = URLComponents(url: try XCTUnwrap(meeting.request(apiKey: "k").url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertNil(meetingQuery.first { $0.name == "language" })
    }

    func testSettingsDefaultAndRoundTrip() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.speechEnglishVariant, "")
        XCTAssertFalse(legacy.meetingTranscriptCleanup)
        var settings = AppSettings()
        settings.speechEnglishVariant = "en-AU"; settings.meetingTranscriptCleanup = true
        let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(saved.speechEnglishVariant, "en-AU")
        XCTAssertTrue(saved.meetingTranscriptCleanup)
    }

    func testMeetingCleanupRejectsAnswersAndEmptyReplies() {
        let original = "so um we we decided to uh ship on friday"
        XCTAssertTrue(MeetingCleanup.accept("So we decided to ship on Friday.", original: original))
        XCTAssertFalse(MeetingCleanup.accept("", original: original))
        XCTAssertFalse(MeetingCleanup.accept(String(repeating: "Here is a summary of the meeting. ", count: 5), original: original))
    }
}
