import XCTest
@testable import OpenScribe

/// Dictation and meetings record independently, and live dictation text is its own display choice.
final class DictationDuringMeetingTests: XCTestCase {
    private func availability(dictating: Bool = false, pasting: Bool = false, meeting: Bool = false, meetingBusy: Bool = false) -> CaptureAvailability {
        CaptureAvailability(dictationBusy: dictating, pasting: pasting, meetingActive: meeting, meetingBusy: meetingBusy)
    }

    func testDictationCanStartWhileAMeetingRecordsPausesOrSaves() {
        XCTAssertTrue(availability(meeting: true).canStartDictation)
        XCTAssertTrue(availability(meeting: true, meetingBusy: true).canStartDictation)
        XCTAssertTrue(availability().canStartDictation)
    }

    func testMeetingCanStartWhileDictating() {
        XCTAssertTrue(availability(dictating: true).canStartMeeting)
        XCTAssertFalse(availability(dictating: true, meeting: true).canStartMeeting, "One meeting at a time")
        XCTAssertFalse(availability(meetingBusy: true).canStartMeeting)
    }

    func testEachCaptureOnlyWaitsForItself() {
        XCTAssertFalse(availability(dictating: true, meeting: true).canStartDictation)
        XCTAssertFalse(availability(pasting: true).canStartDictation)
        XCTAssertTrue(availability(pasting: true).canStartMeeting)
    }

    func testDictationChimesStayOutOfARecordingMeeting() {
        XCTAssertTrue(CaptureAvailability.playsDictationSound(enabled: true, meetingRecording: false))
        XCTAssertFalse(CaptureAvailability.playsDictationSound(enabled: true, meetingRecording: true))
        XCTAssertFalse(CaptureAvailability.playsDictationSound(enabled: false, meetingRecording: false))
    }

    // MARK: - Live dictation text

    private func shows(_ settings: AppSettings, phase: CapturePhase = .recording, transcript: String = "hello there",
                       notice: Bool = false, shortMeeting: Bool = false) -> Bool {
        CaptureAvailability.showsLiveDictationText(phase: phase, settings: settings, transcript: transcript,
                                                   noticeVisible: notice, shortMeetingPending: shortMeeting)
    }

    func testLiveTextFollowsItsOwnToggle() {
        var settings = AppSettings()
        XCTAssertTrue(settings.showLiveDictationText, "On by default")
        XCTAssertTrue(shows(settings))
        settings.showLiveDictationText = false
        XCTAssertFalse(shows(settings))
        XCTAssertTrue(settings.dictationLiveTranscription, "Hiding the text leaves live transcription running")
        XCTAssertTrue(settings.meetingLiveTranscription, "and never touches meetings")
    }

    func testLiveTextNeedsLiveTranscription() {
        var settings = AppSettings()
        settings.dictationLiveTranscription = false
        XCTAssertFalse(shows(settings))
        XCTAssertTrue(settings.showLiveDictationText, "The display choice is kept for when it is turned back on")
    }

    func testLiveTextOnlyWhileRecordingWithWords() {
        let settings = AppSettings()
        for phase in [CapturePhase.idle, .transcribing, .cleaning, .ready] { XCTAssertFalse(shows(settings, phase: phase)) }
        XCTAssertFalse(shows(settings, transcript: ""))
        XCTAssertFalse(shows(settings, notice: true))
        XCTAssertFalse(shows(settings, shortMeeting: true))
    }

    func testLiveTextChoiceIsSavedUnderTheExistingKey() throws {
        var settings = AppSettings()
        settings.showLiveDictationText = false
        let data = try JSONEncoder().encode(settings)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["showDictationPreview"] as? Bool, false)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: data).showLiveDictationText)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"showDictationPreview":false}"#.utf8))
        XCTAssertFalse(legacy.showLiveDictationText)
    }

    func testLiveDictationSettingIsFindable() {
        XCTAssertEqual(SettingsTopic.matches("live transcript").first, .liveDictation)
        XCTAssertTrue(SettingsTopic.matches("push to talk").contains(.liveDictation))
        XCTAssertEqual(SettingsTopic.liveDictation.section, .general)
    }

    // MARK: - Controller

    @MainActor
    func testIdleControllerAllowsBothCaptures() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        XCTAssertTrue(app.canStartDictation)
        XCTAssertTrue(app.canStartMeeting)
        XCTAssertFalse(app.isDictatingDuringMeeting)
        XCTAssertFalse(app.showsLiveDictation)
        XCTAssertTrue(app.updateSettings { $0.showLiveDictationText = false })
        XCTAssertFalse(app.settings.showDictationPreview)
        XCTAssertTrue(app.settings.dictationLiveTranscription)
    }
}
