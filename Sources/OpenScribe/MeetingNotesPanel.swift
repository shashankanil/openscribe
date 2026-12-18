import AppKit
import SwiftUI

/// A small floating window for writing notes during a meeting, opened from the Flowbar.
/// Closing it only hides the notes; the meeting keeps recording.
final class MeetingNotesPanel: NSPanel {
    let meetingID: UUID
    let selection = MeetingPanelSelection()
    private let store: MeetingStore
    var onClose: (() -> Void)?
    private var compactFrame: NSRect?

    static func expandedFrame(in visible: NSRect) -> NSRect {
        let width = min(visible.width, max(400, (visible.width / 2).rounded()))
        return NSRect(x: visible.maxX - width, y: visible.minY, width: width, height: visible.height)
    }

    private func toggleSize() {
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return }
        if var frame = compactFrame {
            compactFrame = nil
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
            setFrame(frame, display: true, animate: true)
        } else {
            compactFrame = frame
            setFrame(Self.expandedFrame(in: visible), display: true, animate: true)
        }
    }

    @MainActor
    init(controller: AppController, meetingID: UUID) {
        self.meetingID = meetingID
        store = controller.meetings.store
        super.init(contentRect: NSRect(x: 0, y: 0, width: 540, height: 580),
                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        title = "Meeting notes"
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        minSize = NSSize(width: 320, height: 370)
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        backgroundColor = NSColor(FlowTheme.background)
        let host = NSHostingView(rootView: MeetingNotesView(
            controller: controller, meetings: controller.meetings, meetingID: meetingID,
            resize: { [weak self] in self?.toggleSize() }, dismiss: { [weak self] in self?.close() }, selection: selection
        ))
        host.sizingOptions = []
        contentView = host
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) { close() }

    // A global shortcut can stop recording while the transcript sheet has unsaved text.
    func closeAfterEditing() {
        guard attachedSheet != nil else { close(); return }
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didEndSheetNotification, object: self)
        center.addObserver(self, selector: #selector(finishClosing), name: NSWindow.didEndSheetNotification, object: self)
    }

    @objc private func finishClosing(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.closeAfterEditing() }
    }

    override func close() {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEndSheetNotification, object: self)
        store.rename(meetingID, to: selection.title)
        selection.title = nil
        makeFirstResponder(nil)
        super.close()
        onClose?()
        onClose = nil
    }
}

@MainActor
final class MeetingPanelSelection: ObservableObject {
    @Published var transcript = false
    @Published var title: String?
}

/// An untouched title always follows the record, even if the other window just renamed it.
struct MeetingTitleField: View {
    let store: MeetingStore
    let record: MeetingRecord
    @Binding var draft: String?
    var compact = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextField("Meeting title", text: Binding(get: { draft ?? record.title }, set: { draft = $0 }))
                .textFieldStyle(.plain).font(.system(size: compact ? 17 : 28, weight: .semibold))
                .tracking(compact ? -0.3 : -0.7)
                .focused($focused)
                .onSubmit { commit(); focused = false }
                .onExitCommand { draft = nil; focused = false }
                .accessibilityLabel("Meeting title").help(record.title)
            FlowIconButton(symbol: focused ? "checkmark" : "pencil", help: focused ? "Save title" : "Rename meeting", size: 24) {
                focused.toggle()
            }
        }
        .onChange(of: focused) { _, editing in if !editing { commit() } }
    }

    private func commit() {
        store.rename(record.id, to: draft)
        draft = nil
    }
}

struct MeetingNotesView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var meetings: MeetingController
    let meetingID: UUID
    let resize: () -> Void
    let dismiss: () -> Void
    @State private var expanded = false
    @ObservedObject var selection: MeetingPanelSelection

    private var record: MeetingRecord? { meetings.store.record(meetingID) }
    private var screenshots: [NoteCapture] { controller.store.meetingScreenshots(meetingID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let notice = meetings.captureNotice {
                Label(notice, systemImage: "speaker.badge.exclamationmark")
                    .font(.callout).foregroundStyle(FlowTheme.warning)
                    .lineLimit(3).help(notice)
            }
            FlowTabs(items: [(false, "My notes"), (true, record?.liveTranscription == true ? "Live transcript" : "Transcript")],
                     selection: $selection.transcript)
            if let record {
                if selection.transcript {
                    TranscriptReader(controller: controller, record: record)
                } else {
                    GeometryReader { area in
                        ScrollView {
                            MeetingEditor(title: "My notes", prompt: "Write down what matters. Your notes guide the summary.",
                                          text: Binding(get: { self.record?.userNotes ?? "" },
                                                        set: { meetings.store.edit(meetingID, \.userNotes, text: $0) }),
                                          minimumHeight: max(90, area.size.height - 40), autofocus: true)
                        }
                    }
                    if !screenshots.isEmpty { screenshotStrip }
                }
            }
            footer
        }
        .padding(.horizontal, 18).padding(.top, 30).padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlowTheme.background)
        .foregroundStyle(FlowTheme.ink)
        .onDisappear { save() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle().fill(meetings.isPaused ? FlowTheme.inkFaint : FlowTheme.recording).frame(width: 7, height: 7)
            if let record { MeetingTitleField(store: meetings.store, record: record, draft: $selection.title, compact: true) }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(meetings.isPaused ? "Paused · \(FlowFormat.duration(meetings.elapsed))" : FlowFormat.duration(meetings.elapsed))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(FlowTheme.inkFaint)
            }
            Spacer(minLength: 0)
            FlowIconButton(symbol: expanded ? "arrow.down.right.and.arrow.up.left" : "rectangle.righthalf.inset.filled",
                           help: expanded ? "Restore floating size" : "Fill the right half of this display") {
                resize()
                expanded.toggle()
            }
            Button {
                save()
                controller.openMeeting(meetingID)
                dismiss()
            } label: {
                Image(systemName: "arrow.up.forward.app").font(.system(size: 12))
            }
            .buttonStyle(.plain).foregroundStyle(FlowTheme.inkMuted)
            .help("Open the full meeting")
        }
    }

    private var screenshotStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(screenshots) { capture in
                    if let name = capture.attachment {
                        ScreenshotThumbnail(url: controller.store.attachmentURL(name), maxSize: CGSize(width: 120, height: 72))
                    }
                }
            }
        }
        .frame(height: 74)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                controller.takeScreenshot(.area)
            } label: {
                Label("Screenshot", systemImage: "camera.viewfinder")
            }
            .buttonStyle(.flow(.ghost, size: .small))
            .disabled(controller.screenshotInProgress)
            .help(screenshotHint)
            Spacer(minLength: 0)
            Button("Done") { save(); dismiss() }
                .buttonStyle(.flowPrimary)
                .keyboardShortcut(.cancelAction)
                .help("Close notes. The meeting keeps recording.")
        }
    }

    private var screenshotHint: String {
        let shortcut = controller.settings.shortcut(for: .screenshotArea).map { " (\($0.display) works anywhere)" } ?? ""
        return "Add a screenshot to this meeting\(shortcut)"
    }

    private func save() { meetings.store.flush(meetingID) }
}
