import AppKit
import SwiftUI
import XCTest
@testable import OpenScribe

/// The Flowbar is visible by default on a new Mac, and the menu bar panel closes when you click away.
final class FlowbarVisibilityTests: XCTestCase {
    func testNewProfileKeepsFlowbarOnScreen() {
        XCTAssertTrue(AppSettings().showOverlayWhenIdle)
    }

    func testProfileWithoutTheKeyDefaultsToVisible() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(settings.showOverlayWhenIdle)
    }

    func testSavedChoiceIsKept() throws {
        for saved in [false, true] {
            var settings = AppSettings()
            settings.showOverlayWhenIdle = saved
            let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(decoded.showOverlayWhenIdle, saved)
        }
        let explicitOff = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"showOverlayWhenIdle":false}"#.utf8))
        XCTAssertFalse(explicitOff.showOverlayWhenIdle)
    }

    @MainActor
    func testRecoveryRestoresMissingSidePanelAndRespectsIdlePreference() throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("Requires a display") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        _ = NSApplication.shared
        let panel = OverlayPanel(controller: app)
        panel.show()
        defer { panel.orderOut(nil) }
        XCTAssertFalse(panel.canHide)
        XCTAssertEqual(panel.model.dock, .right)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllApplications))
        panel.orderOut(nil)
        panel.checkVisibility()
        XCTAssertTrue(panel.isVisible)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView?.isHidden = true
        panel.level = .normal
        panel.checkVisibility()
        XCTAssertEqual(panel.alphaValue, 1)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertFalse(try XCTUnwrap(panel.contentView).isHidden)
        XCTAssertEqual(panel.level, .statusBar)
        app.hideFlowbar()
        panel.orderOut(nil)
        panel.checkVisibility()
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testSameNameAndDisconnectedDisplays() throws {
        let screens = [("Display", "b"), ("Display", "a")]
        var placement = FlowbarPlacement(screen: "Display", x: 0.7, y: 0.6)
        XCTAssertNil(OverlayPanel.pinnedScreenIndex(placement, screens: screens))
        XCTAssertEqual(OverlayPanel.pinnedScreenIndex(placement, screens: [screens[0]]), 0)
        placement.displayUUID = "a"
        XCTAssertEqual(OverlayPanel.pinnedScreenIndex(placement, screens: screens), 1)
        XCTAssertNil(OverlayPanel.pinnedScreenIndex(placement, screens: [screens[0]]))
        XCTAssertEqual(try JSONDecoder().decode(FlowbarPlacement.self, from: JSONEncoder().encode(placement)), placement)
    }

    func testQuickPanelClosesOnEscapeAndClicksAway() {
        XCTAssertTrue(QuickPanelDismissal.shouldClose(.key(QuickPanelDismissal.escapeKeyCode)))
        XCTAssertFalse(QuickPanelDismissal.shouldClose(.key(36)), "Return must not close the panel")
        XCTAssertTrue(QuickPanelDismissal.shouldClose(.outsideClick))
        XCTAssertTrue(QuickPanelDismissal.shouldClose(.resignedActive))
        XCTAssertTrue(QuickPanelDismissal.shouldClose(.appClick(inPanel: false, onStatusItem: false)), "A click in another OpenScribe window")
        XCTAssertFalse(QuickPanelDismissal.shouldClose(.appClick(inPanel: true, onStatusItem: false)))
        // The status item toggles the panel itself; closing here too would reopen it at once.
        XCTAssertFalse(QuickPanelDismissal.shouldClose(.appClick(inPanel: false, onStatusItem: true)))
    }

    @MainActor
    func testFlowbarTakesFirstClickWhileInBackground() {
        let host = FlowbarHostingView(rootView: Color.clear)
        XCTAssertTrue(host.acceptsFirstMouse(for: nil))
    }

    @MainActor
    func testFlowbarHoverTrackingWorksInBackgroundAndReportsEdges() {
        let host = FlowbarHostingView(rootView: Color.clear)
        host.frame = NSRect(x: 0, y: 0, width: 100, height: 52)
        var reported: [Bool] = []
        host.onHoverChange = { reported.append($0) }
        host.updateTrackingAreas()
        host.updateTrackingAreas()
        let ours = host.trackingAreas.filter { $0.owner is HoverTracker }
        XCTAssertEqual(ours.count, 1, "Updating tracking areas must not stack duplicates")
        XCTAssertTrue(ours[0].options.contains(.activeAlways), "Hover must work while another app is frontmost")
        let tracker = ours[0].owner as! HoverTracker
        let event = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                           context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        tracker.mouseEntered(with: event)
        tracker.mouseExited(with: event)
        XCTAssertEqual(reported, [true, false])
    }
}
