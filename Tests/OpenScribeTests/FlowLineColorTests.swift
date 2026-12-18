import XCTest
@testable import OpenScribe

final class FlowLineColorTests: XCTestCase {
    func testDefaultsKeepTodaysColoursAndOlderSettingsStillLoad() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(settings.dictationLine, FlowLineColor(preset: .ember))
        XCTAssertEqual(settings.meetingLine, FlowLineColor(preset: .coral))
    }

    func testChoicesSurviveARoundTrip() throws {
        var settings = AppSettings()
        settings.dictationLine = FlowLineColor(preset: .custom, custom: "#12ab9c")
        settings.meetingLine = FlowLineColor(preset: .violet)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.dictationLine.preset, .custom)
        XCTAssertEqual(decoded.dictationLine.custom, "#12AB9C")
        XCTAssertEqual(decoded.meetingLine.preset, .violet)
    }

    func testUnknownOrBrokenValuesFallBackInsteadOfResettingSettings() throws {
        let json = #"{"dictationLine": {"preset": "neon", "custom": "pink"}, "meetingLine": 7, "theme": "dark"}"#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.dictationLine, FlowLineColor(preset: .ember))
        XCTAssertEqual(settings.meetingLine, FlowLineColor(preset: .coral))
        XCTAssertEqual(settings.theme, .dark)
    }

    func testCustomColourDrivesTheGlowAndALighterCore() {
        let line = FlowLineColor(preset: .custom, custom: "#FF0000")
        XCTAssertEqual(line.edgeRGB.0, 1, accuracy: 0.001)
        XCTAssertEqual(line.edgeRGB.1, 0, accuracy: 0.001)
        XCTAssertEqual(line.coreRGB.1, 0.8, accuracy: 0.001)
        XCTAssertEqual(FlowLineColor.normalizedHex(" #a1b2c3 "), "#A1B2C3")
        XCTAssertNil(FlowLineColor.normalizedHex("#12345"))
        XCTAssertEqual(FlowLineColor(preset: .custom, custom: "nope").edgeRGB.0, 0.94, accuracy: 0.01)
    }
}
