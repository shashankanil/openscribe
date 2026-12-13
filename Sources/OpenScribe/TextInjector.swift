import AppKit
import ApplicationServices
import Foundation

enum CharacterViewer {
    static let bundleID = "com.apple.CharacterPaletteIM"

    static func isPicker(_ identifier: String?) -> Bool {
        identifier == bundleID || identifier == "com.apple.inputmethod.EmojiFunctionRowItem"
    }

    // The compact picker can take keyboard input without becoming the active app.
    // Its process also stays alive after dismissal, so check for an on-screen panel.
    @MainActor
    static func checkPasteTarget(_ target: String?) throws {
        if isPicker(target) || isPicker(NSWorkspace.shared.frontmostApplication?.bundleIdentifier) {
            throw TextInjectorError.characterViewerOpen
        }
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        guard !pids.isEmpty else { return }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        if hasVisiblePanel(windows, ownedBy: pids) { throw TextInjectorError.characterViewerOpen }
    }

    static func hasVisiblePanel(_ windows: [[String: Any]], ownedBy pids: Set<pid_t>) -> Bool {
        windows.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  (window[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0 else { return false }
            // The input method also creates a 2 × 16 point caret window.
            return (bounds["Width"] ?? 0) > 16 && (bounds["Height"] ?? 0) > 16
        }
    }
}

enum TextInjector {
    /// Presses ⌘C in the focused app so its selection lands on the clipboard. Needs Accessibility access.
    @MainActor
    static func copySelection() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options),
              let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: false) else { return false }
        // Only ⌘, even while the shortcut's own modifiers are still held down.
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    @MainActor
    static func paste(_ text: String, into targetBundleIdentifier: String?) async throws {
        guard !text.isEmpty else { return }
        try CharacterViewer.checkPasteTarget(targetBundleIdentifier)

        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            throw TextInjectorError.accessibilityPermissionDenied
        }

        let pasteboard = NSPasteboard.general
        let targetApplication = targetApplication(for: targetBundleIdentifier)
        if targetBundleIdentifier != nil && targetApplication == nil {
            throw TextInjectorError.targetApplicationUnavailable
        }
        let previous: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        } ?? []
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            throw TextInjectorError.clipboardUnavailable
        }
        // Tell clipboard managers and Phone Link this is a momentary write, not something the user copied.
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))

        let changeCount = pasteboard.changeCount
        if let targetApplication {
            guard targetApplication.activate(options: [.activateAllWindows]) else {
                restore(pasteboard, previous: previous, changeCount: changeCount)
                throw TextInjectorError.targetApplicationUnavailable
            }
        }

        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else {
            restore(pasteboard, previous: previous, changeCount: changeCount)
            throw TextInjectorError.keyboardEventUnavailable
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        defer { restore(pasteboard, previous: previous, changeCount: changeCount) }
        if targetApplication != nil {
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        try Task.checkCancellation()
        // The picker can appear on Globe release while target activation is pending.
        try CharacterViewer.checkPasteTarget(targetBundleIdentifier)
        if let targetApplication, !targetApplication.isActive { throw TextInjectorError.targetApplicationUnavailable }
        guard pasteboard.changeCount == changeCount else { throw TextInjectorError.clipboardUnavailable }
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: 600_000_000)

    }

    private static func targetApplication(for bundleIdentifier: String?) -> NSRunningApplication? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return nil }
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        return applications.first(where: \.isActive) ?? applications.first
    }

    static func restore(_ pasteboard: NSPasteboard, previous: [NSPasteboardItem], changeCount: Int) {
        guard pasteboard.changeCount == changeCount else { return }
        pasteboard.clearContents()
        if !previous.isEmpty { pasteboard.writeObjects(previous) }
    }
}

enum TextInjectorError: LocalizedError {
    case characterViewerOpen
    case accessibilityPermissionDenied
    case clipboardUnavailable
    case keyboardEventUnavailable
    case targetApplicationUnavailable

    var errorDescription: String? {
        switch self {
        case .characterViewerOpen:
            return "Saved to Notes. Close emoji, then choose Paste latest."
        case .accessibilityPermissionDenied:
            return "Enable Accessibility for OpenScribe in System Settings → Privacy & Security → Accessibility."
        case .clipboardUnavailable:
            return "The clipboard could not be prepared for paste."
        case .keyboardEventUnavailable:
            return "macOS did not allow a paste keyboard event."
        case .targetApplicationUnavailable:
            return "The app where dictation started is no longer available."
        }
    }
}
