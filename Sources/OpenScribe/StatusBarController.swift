import AppKit
import Combine
import SwiftUI

/// Decides which events close the menu bar quick panel. Kept pure so it can be tested without windows.
enum QuickPanelDismissal {
    static let escapeKeyCode: UInt16 = 53

    enum Event: Equatable {
        /// A key press while OpenScribe is frontmost.
        case key(UInt16)
        /// A mouse press in another app (from a global monitor).
        case outsideClick
        /// A mouse press in one of OpenScribe's windows.
        case appClick(inPanel: Bool, onStatusItem: Bool)
        /// OpenScribe stopped being the frontmost app.
        case resignedActive
    }

    static func shouldClose(_ event: Event) -> Bool {
        switch event {
        case let .key(code): return code == escapeKeyCode
        case .outsideClick, .resignedActive: return true
        // The status item's own click toggles the panel itself; closing here too would reopen it.
        case let .appClick(inPanel, onStatusItem): return !inPanel && !onStatusItem
        }
    }
}

/// Left click opens quick capture controls; right click retains the native menu.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let controller: AppController
    private let item: NSStatusItem
    private var subscription: AnyCancellable?
    private let popover = NSPopover()
    /// A transient popover only closes itself while OpenScribe is frontmost, and macOS 14+ may refuse to
    /// activate a menu bar app, so clicks elsewhere and Escape are also watched for directly.
    private var dismissMonitors: [Any] = []
    private var resignObserver: NSObjectProtocol?

    init(controller: AppController) {
        self.controller = controller
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: QuickPanelView(controller: controller, close: { [weak self] in self?.popover.performClose(nil) }))
        subscription = controller.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.updateIndicator() }
        }
        if let button = item.button {
            updateIndicator()
            button.toolTip = "OpenScribe — click for controls, right-click for menu"
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    private func updateIndicator() {
        let recording = controller.meetings.isRecording || controller.capturePhase == .recording
        let paused = controller.meetings.isPaused
        // Draw the same vector wave as the app logo, without its tile/background.
        // A template image lets macOS choose the correct monochrome menu-bar tint.
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setStrokeColor(NSColor.black.cgColor)
            context.setFillColor(NSColor.black.cgColor)
            context.setLineWidth(1.8)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            let wave = WhisperlightWave().path(in: CGRect(x: 1.5, y: 3, width: 15, height: 12))
            context.addPath(wave.cgPath)
            context.strokePath()
            if recording {
                context.fillEllipse(in: CGRect(x: 7.5, y: 15, width: 3, height: 3))
            } else if paused {
                context.fill(CGRect(x: 6.5, y: 15, width: 1.5, height: 3))
                context.fill(CGRect(x: 10, y: 15, width: 1.5, height: 3))
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = recording ? "OpenScribe — recording" : paused ? "OpenScribe — meeting paused" : "Open OpenScribe"
        item.button?.image = image
        item.button?.contentTintColor = nil
        item.button?.toolTip = recording ? "Recording — click to open controls" : paused ? "Meeting paused — click to open controls" : "OpenScribe — click for controls, right-click for menu"
    }

    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            popover.performClose(nil)
            let menu = NSMenu()
            let dictating = controller.capturePhase == .recording
            let status = NSMenuItem(title: dictating && controller.meetings.occupiesCapture ? "● Dictating during a meeting"
                                    : dictating ? "● Recording dictation" : controller.meetings.occupiesCapture ? "● Meeting in progress" : "OpenScribe",
                                    action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            menu.addItem(.separator())
            menu.addItem(action("Today’s note", #selector(openToday)))
            menu.addItem(action("Open OpenScribe", #selector(openWorkspace)))
            menu.addItem(action("Meetings", #selector(openMeetings)))
            menu.addItem(action("Settings…", #selector(openSettings)))
            let updates = UpdateController.shared
            if let ready = updates.readyVersion {
                let install = action("Install Update and Relaunch (\(ready))", #selector(installUpdate))
                install.isEnabled = updates.canInstallNow
                menu.addItem(install)
            } else if updates.isAvailable {
                let check = action("Check for Updates…", #selector(checkForUpdates))
                check.isEnabled = updates.canCheckForUpdates
                menu.addItem(check)
            }
            menu.addItem(.separator())
            let capture = action(controller.capturePhase == .recording ? "Finish dictation" : "Start dictation", #selector(toggleCapture))
            capture.isEnabled = controller.capturePhase == .recording || controller.canStartDictation
            menu.autoenablesItems = false
            menu.addItem(capture)
            let paste = action("Paste latest note", #selector(pasteLast))
            paste.isEnabled = controller.canPasteLast
            menu.addItem(paste)
            if controller.capturePhase == .recording || controller.capturePhase == .transcribing || controller.capturePhase == .cleaning {
                menu.addItem(action("Cancel dictation", #selector(cancelCapture)))
            }
            if controller.hasFailedRecording {
                menu.addItem(action("Retry failed recording", #selector(retry)))
            }
            if controller.calendar.trackedTitle != nil {
                menu.addItem(action("Not happening — stop without transcribing", #selector(declineCalendar)))
            }
            let meeting = action(controller.meetings.activeID != nil ? "Finish meeting" : "Start meeting", #selector(toggleMeeting))
            meeting.isEnabled = controller.meetings.activeID != nil ? !controller.meetings.isBusy : controller.canStartMeeting
            menu.addItem(meeting)
            let screenshots = NSMenuItem(title: "Screenshot to today", action: nil, keyEquivalent: "")
            let kinds = NSMenu()
            for (index, kind) in ScreenshotKind.allCases.enumerated() {
                let entry = action(kind.title, #selector(screenshot(_:)))
                entry.tag = index
                kinds.addItem(entry)
            }
            screenshots.submenu = kinds
            menu.addItem(screenshots)
            menu.addItem(.separator())
            let flowbar = action("Keep Flowbar on screen", #selector(toggleFlowbar))
            flowbar.state = controller.settings.showOverlayWhenIdle ? .on : .off
            menu.addItem(flowbar)
            menu.addItem(action("Show me the Flowbar", #selector(revealFlowbar)))
            menu.addItem(.separator())
            menu.addItem(action("Quit OpenScribe", #selector(quit)))
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showQuickPanel()
        }
    }

    func showQuickPanel() {
        guard let button = item.button else { return }
        // Frontmost, the popover can take Escape and closes on its own when you click away.
        // Dictation from the panel returns to the app used before (see toggleCaptureFromQuickPanel).
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        startDismissMonitoring()
    }

    private func startDismissMonitoring() {
        stopDismissMonitoring()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss(.outsideClick) }
        }) { dismissMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleLocal(event) ?? false }
            return consumed ? nil : event
        }) { dismissMonitors.append(local) }
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss(.resignedActive) }
        }
    }

    private func stopDismissMonitoring() {
        dismissMonitors.forEach(NSEvent.removeMonitor)
        dismissMonitors.removeAll()
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
    }

    private func handleLocal(_ event: NSEvent) -> Bool {
        guard popover.isShown else { return false }
        let kind: QuickPanelDismissal.Event
        if event.type == .keyDown {
            kind = .key(event.keyCode)
        } else {
            let panelWindow = popover.contentViewController?.view.window
            kind = .appClick(inPanel: event.window != nil && event.window === panelWindow,
                             onStatusItem: event.window != nil && event.window === item.button?.window)
        }
        guard QuickPanelDismissal.shouldClose(kind) else { return false }
        popover.performClose(nil)
        // Swallow Escape so it doesn't also reach whatever is behind the panel.
        return event.type == .keyDown
    }

    private func dismiss(_ event: QuickPanelDismissal.Event) {
        guard popover.isShown, QuickPanelDismissal.shouldClose(event) else { return }
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        stopDismissMonitoring()
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }
    @objc private func openWorkspace() { controller.openWorkspace() }
    @objc private func openMeetings() { controller.workspaceSection = .meetings; controller.openMainWindow() }
    @objc private func openSettings() { controller.openSettings() }
    @objc private func checkForUpdates() { UpdateController.shared.checkForUpdates() }
    @objc private func installUpdate() { UpdateController.shared.installAndRelaunch() }
    @objc private func toggleCapture() { controller.toggleCapture() }
    @objc private func cancelCapture() { controller.cancelCapture() }
    @objc private func pasteLast() { controller.pasteLastDictation() }
    @objc private func retry() { controller.retryFailedRecording() }
    @objc private func declineCalendar() { controller.calendar.decline() }
    @objc private func toggleMeeting() { controller.toggleMeeting() }
    @objc private func openToday() { controller.openDayNote() }
    @objc private func screenshot(_ sender: NSMenuItem) { controller.takeScreenshot(ScreenshotKind.allCases[sender.tag]) }
    @objc private func revealFlowbar() { controller.revealFlowbar() }
    @objc private func toggleFlowbar() { controller.updateSettings { $0.showOverlayWhenIdle.toggle() } }
    @objc private func quit() { NSApp.terminate(nil) }
}


struct QuickPanelView: View {
    @ObservedObject var controller: AppController
    @ObservedObject private var updates = UpdateController.shared
    let close: () -> Void
    @State private var copiedID: UUID?

    init(controller: AppController, close: @escaping () -> Void) {
        self.controller = controller
        self.close = close
    }

    private var recording: Bool { controller.capturePhase == .recording }
    private var processing: Bool { controller.capturePhase == .transcribing || controller.capturePhase == .cleaning }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) {
                WhisperlightLogo(size: 29)
                VStack(alignment: .leading, spacing: 2) {
                    Text("OpenScribe").font(.system(size: 14, weight: .semibold))
                    Text(recording ? "Listening" : processing ? "Working on your words" : "A little less typing")
                        .font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted)
                }
                Spacer()
                FlowIconButton(symbol: "scope", help: "Show Flowbar on this display") { close(); controller.revealFlowbar() }
                FlowIconButton(symbol: "house", help: "Home — open Notes") { close(); controller.openWorkspace() }
                FlowIconButton(symbol: "gearshape", help: "Settings") { close(); controller.openSettings() }
            }
            if controller.meetings.occupiesCapture {
                FlowBanner(symbol: "person.2.wave.2", tint: FlowTheme.recording, title: controller.meetings.isPaused ? "Meeting paused" : "Recording a meeting") {
                    Button("Open") { close(); controller.openMeeting(controller.meetings.activeID) }.buttonStyle(.flow(.secondary, size: .small))
                    Button("Stop") { close(); controller.meetings.finish() }.buttonStyle(.flow(.destructive, size: .small))
                        .disabled(controller.meetings.isBusy)
                }
            }
            if !controller.setupReadiness.canDictate && !controller.isDictationBusy {
                if !controller.meetings.occupiesCapture {
                    Text("Connect a provider and allow the microphone to start.").font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
                    Button("Finish setup") { close(); controller.showOnboarding() }.buttonStyle(.flow(.primary, size: .large, fullWidth: true))
                }
            } else {
                if recording || processing {
                    HStack {
                        RecorderSquiggle(recorder: controller.recorder, color: recording ? FlowTheme.recording : FlowTheme.accent,
                                         motion: recording ? .live : .flowing)
                            .frame(width: 72, height: 20)
                        Spacer()
                        if recording {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(FlowFormat.duration(context.date.timeIntervalSince(controller.captureStartedAt ?? context.date)))
                                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(FlowTheme.inkMuted)
                            }
                        }
                        FlowIconButton(symbol: "xmark", help: "Cancel dictation") { close(); controller.cancelCapture() }
                    }
                }
                Button {
                    close()
                    if recording { controller.finishCapture() } else { controller.toggleCaptureFromQuickPanel() }
                } label: {
                    Label(recording ? "Stop & save" : processing ? controller.captureHint : "Start dictation", systemImage: recording ? "stop.fill" : "mic.fill")
                }.buttonStyle(.flow(.primary, size: .large, fullWidth: true)).disabled(processing || !recording && !controller.canStartDictation)
                .help(controller.meetings.occupiesCapture ? "The meeting keeps recording while you dictate." : "")
                if !controller.meetings.occupiesCapture {
                    HStack(spacing: 8) {
                        Button { close(); controller.startMeeting() } label: { Label("Meeting", systemImage: "person.2.wave.2") }
                            .buttonStyle(.flow(.secondary, fullWidth: true)).disabled(!controller.canStartMeeting)
                        Menu {
                            ForEach(ScreenshotKind.allCases, id: \.self) { kind in
                                Button(kind.title) { close(); controller.takeScreenshot(kind) }
                            }
                        } label: { Label("Screenshot", systemImage: "camera.viewfinder") } primaryAction: {
                            close(); controller.takeScreenshot(.area)
                        }
                        .menuStyle(.button).buttonStyle(.flow(.secondary, fullWidth: true))
                    }
                    if !recording && !processing, let hint = controller.settings.dictationHint {
                        HStack { FlowKeycaps(shortcut: hint); Text("tap or hold to dictate in any app").font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted) }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            if let ready = updates.readyVersion {
                FlowBanner(symbol: "arrow.down.circle", title: "Update ready", detail: "OpenScribe \(ready) is downloaded.") {
                    Button("Relaunch") { close(); updates.installAndRelaunch() }.buttonStyle(.flow(.secondary, size: .small))
                        .disabled(!updates.canInstallNow).help(updates.canInstallNow ? "Install and relaunch" : "Finish recording first")
                }
            }
            if controller.hasFailedRecording {
                FlowBanner(symbol: "arrow.clockwise", tint: FlowTheme.warning, title: "Recording ready to retry") {
                    Button("Retry") { close(); controller.retryFailedRecording() }.buttonStyle(.flow(.secondary, size: .small)).disabled(controller.isDictationBusy)
                }
            }
            if !controller.notes.isEmpty {
                Rectangle().fill(FlowTheme.line).frame(height: 1)
                HStack {
                    Text("RECENT NOTES").font(.system(size: 10, weight: .semibold)).tracking(0.7).foregroundStyle(FlowTheme.inkFaint)
                    Spacer()
                    Button("Today") { close(); controller.openDayNote() }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(FlowTheme.accent)
                }
                VStack(spacing: 2) {
                    ForEach(controller.notes.prefix(3)) { note in
                        Button {
                            FlowFormat.copy(note.latestText)
                            copiedID = note.id
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(note.latestText.isEmpty ? note.displayTitle : note.latestText).font(.system(size: 12.5)).lineLimit(2).multilineTextAlignment(.leading)
                                    HStack(spacing: 4) {
                                        Text(note.lastCapturedAt, style: .relative)
                                        if note.isDailyNote { Text("·"); Text(note.captureCountLabel) }
                                    }.font(.system(size: 10.5)).foregroundStyle(FlowTheme.inkFaint)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: copiedID == note.id ? "checkmark" : "doc.on.doc")
                                    .foregroundStyle(copiedID == note.id ? FlowTheme.success : FlowTheme.inkFaint)
                            }.padding(8).contentShape(Rectangle()).flowHoverHighlight(radius: 8)
                        }.buttonStyle(.plain).help(note.isDailyNote ? "Copy latest capture" : "Copy note")
                    }
                }
            }
            Rectangle().fill(FlowTheme.line).frame(height: 1)
            HStack {
                Button("Meetings") { close(); controller.open(.meetings) }.buttonStyle(.flow(.ghost, size: .small))
                Button("Paste latest") { close(); controller.pasteLastFromQuickPanel() }.buttonStyle(.flow(.ghost, size: .small)).disabled(!controller.canPasteLast)
                Spacer()
                FlowIconButton(symbol: "power", help: "Quit OpenScribe", size: 24) { close(); NSApp.terminate(nil) }
            }
        }
        .padding(18).frame(width: 340).background(FlowTheme.background).tint(FlowTheme.accent)
        .onDisappear { copiedID = nil }
    }
}
