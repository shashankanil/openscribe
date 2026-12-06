import AppKit
import XCTest
@testable import OpenScribe

/// The pill must clamp to the screen it is on, even when its window still sits on another display.
final class FlowbarPlacementTests: XCTestCase {
    // A 1440×900 built-in display, with a 2560×1440 external display to its right whose bottom edges line up.
    private let builtIn = (frame: NSRect(x: 0, y: 0, width: 1440, height: 900), visible: NSRect(x: 0, y: 0, width: 1440, height: 875))
    private let external = (frame: NSRect(x: 1440, y: 0, width: 2560, height: 1440), visible: NSRect(x: 1440, y: 0, width: 2560, height: 1415))

    func testPointOnExternalDisplayUsesThatDisplay() {
        let frame = OverlayPanel.nearestFrame(to: NSPoint(x: 2720, y: 40), in: [builtIn, external])
        XCTAssertEqual(frame, external.visible)
    }

    func testPointOnBuiltInDisplayUsesBuiltIn() {
        XCTAssertEqual(OverlayPanel.nearestFrame(to: NSPoint(x: 720, y: 40), in: [builtIn, external]), builtIn.visible)
    }

    /// Above the shorter built-in display there is no screen; the nearest one wins instead of the main one.
    func testPointInGapBetweenDisplaysUsesNearest() {
        XCTAssertEqual(OverlayPanel.nearestFrame(to: NSPoint(x: 1300, y: 1200), in: [builtIn, external]), builtIn.visible)
        XCTAssertEqual(OverlayPanel.nearestFrame(to: NSPoint(x: 1500, y: 1200), in: [builtIn, external]), external.visible)
    }

    /// A position saved on a display that is no longer connected comes back on the nearest remaining one.
    func testPointOnDisconnectedDisplayUsesNearestRemaining() {
        XCTAssertEqual(OverlayPanel.nearestFrame(to: NSPoint(x: 3000, y: 300), in: [builtIn]), builtIn.visible)
        XCTAssertEqual(OverlayPanel.nearestFrame(to: NSPoint(x: -900, y: 300), in: [builtIn]), builtIn.visible)
    }

    func testNoScreensGivesNil() {
        XCTAssertNil(OverlayPanel.nearestFrame(to: .zero, in: []))
    }
}
