import XCTest
@testable import OpenScribe

final class SettingsNavigationTests: XCTestCase {
    func testEverySettingsPageHasSearchDestinations() {
        XCTAssertEqual(Set(SettingsTopic.allCases.map(\.section)), Set(WorkspaceSection.settings))
        for topic in SettingsTopic.allCases {
            XCTAssertTrue(SettingsTopic.matches(topic.rawValue).contains(topic))
        }
    }

    func testSearchUsesSettingLabelsAndCommonNames() {
        XCTAssertEqual(SettingsTopic.matches("floating PILL"), [.flowbar])
        XCTAssertEqual(SettingsTopic.matches("jira"), [.tickets])
        XCTAssertEqual(SettingsTopic.matches("learn spelling"), [.corrections])
        XCTAssertEqual(SettingsTopic.matches("screen recording").first, .calendar)
        XCTAssertEqual(SettingsTopic.matches("send to phone").first, .send)
        XCTAssertTrue(SettingsTopic.matches("no such setting").isEmpty)
    }
}
