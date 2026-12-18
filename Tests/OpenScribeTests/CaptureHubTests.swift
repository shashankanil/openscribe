import AVFoundation
import AppKit
import SwiftUI
import XCTest
@testable import OpenScribe

@MainActor
final class CaptureHubTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-hub-\(UUID())")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Shortcuts

    func testLegacyHoldShortcutMovesToPushToTalkWithoutConflicts() throws {
        let legacy = #"{"shortcutKeyCode": 49, "shortcutModifiers": 524288, "shortcutDisplay": "⌥ Space", "dictationMode": "holdToTalk"}"#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(settings.shortcut(for: .holdToTalk), .optionSpace)
        // The default dictate key would collide with the user's existing key, so it stays unset.
        XCTAssertNil(settings.shortcut(for: .dictate))
        XCTAssertNotNil(settings.shortcut(for: .screenshotArea))
    }

    func testLegacyToggleShortcutKeepsItsKeyAndGainsCaptureDefaults() throws {
        let legacy = #"{"shortcutKeyCode": 63, "shortcutModifiers": 8388608, "shortcutDisplay": "Globe", "dictationMode": "toggle"}"#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(legacy.utf8))
        // Globe always records while held.
        XCTAssertEqual(settings.shortcut(for: .holdToTalk), .globe)
        XCTAssertEqual(settings.shortcut(for: .dictate), .optionSpace)
        XCTAssertEqual(settings.shortcut(for: .meeting)?.display, "⌥⇧ M")
    }

    func testAssigningATakenShortcutMovesIt() {
        var settings = AppSettings()
        let displaced = settings.assign(.optionSpace, to: .holdToTalk)
        XCTAssertEqual(displaced, .dictate)
        XCTAssertNil(settings.shortcut(for: .dictate))
        XCTAssertEqual(settings.shortcut(for: .holdToTalk), .optionSpace)
        XCTAssertEqual(settings.dictationHint, "⌥ Space")
        XCTAssertEqual(settings.dictationMode, .holdToTalk)
    }

    func testShortcutsRoundTrip() throws {
        var settings = AppSettings()
        settings.assign(KeyShortcut(keyCode: 3, modifiers: [.control, .option]), to: .pasteLast)
        settings.flowbarPlacement = FlowbarPlacement(screen: "Built-in", x: 0.25, y: 0.9)
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.shortcuts, settings.shortcuts)
        XCTAssertEqual(restored.shortcut(for: .pasteLast)?.display, "⌃⌥ F")
        XCTAssertEqual(restored.flowbarPlacement, settings.flowbarPlacement)
    }

    // MARK: - Day timeline

    func testMeetingScreenshotsStayInTheDayWhenTheMeetingIsDeleted() throws {
        let store = AppStore(rootURL: root)
        let meetingID = UUID()
        let start = Date()
        store.addCapture(NoteCapture(id: UUID(), createdAt: start, title: "Sync", rawText: "", text: "", duration: 0,
                                     sourceApplication: nil, sourceBundleIdentifier: nil, kind: .meeting, meetingID: meetingID))
        for offset in [120.0, 60.0] {
            store.addCapture(NoteCapture(id: UUID(), createdAt: start.addingTimeInterval(offset), title: "", rawText: "", text: "", duration: 0,
                                         sourceApplication: nil, sourceBundleIdentifier: nil, kind: .screenshot,
                                         attachment: "Shot-\(Int(offset)).png", meetingID: meetingID))
        }
        XCTAssertEqual(store.meetingScreenshots(meetingID).map(\.attachment), ["Shot-60.png", "Shot-120.png"])

        store.removeMeetingEntries(meetingID)
        XCTAssertTrue(store.meetingScreenshots(meetingID).isEmpty)
        let kinds = store.notes.flatMap { $0.captures ?? [] }.map(\.entryKind)
        XCTAssertEqual(kinds, [.screenshot, .screenshot], "Deleting a meeting keeps its screenshots in the day note")
    }

    func testScreenshotsMeetingsAndWrittenEntriesJoinTheDay() throws {
        let store = AppStore(rootURL: root)
        let morning = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!
        let dictationID = UUID()
        store.addNote(id: dictationID, createdAt: morning, rawText: "hello", cleanedText: "Hello.", duration: 2, sourceApplication: "Notes")
        try FileManager.default.createDirectory(at: store.attachmentsURL, withIntermediateDirectories: true)
        let file = "Screenshot-test.png"
        try Data([0x89]).write(to: store.attachmentURL(file))
        let meetingID = UUID()
        store.addCapture(NoteCapture(id: UUID(), createdAt: morning.addingTimeInterval(60), title: "", rawText: "", text: "", duration: 0,
                                     sourceApplication: "Safari", sourceBundleIdentifier: nil, kind: .screenshot, attachment: file,
                                     recognizedText: "Quarterly revenue"))
        store.addCapture(NoteCapture(id: UUID(), createdAt: morning.addingTimeInterval(120), title: "Design sync", rawText: "", text: "",
                                     duration: 0, sourceApplication: nil, sourceBundleIdentifier: nil, kind: .meeting, meetingID: meetingID))

        let restored = AppStore(rootURL: root)
        let day = try XCTUnwrap(restored.dayNote(for: morning))
        XCTAssertEqual(restored.notes.count, 1)
        XCTAssertEqual(day.id, dictationID)
        XCTAssertEqual(day.captures?.map(\.entryKind), [.dictation, .screenshot, .meeting])
        XCTAssertEqual(day.displayText, "Hello.")
        XCTAssertTrue(day.captures?.contains { $0.matches("revenue") } == true)
        XCTAssertEqual(EntryCounts(day).summary, "1 dictation · 1 meeting · 1 screenshot")

        restored.removeMeetingEntries(meetingID)
        XCTAssertEqual(restored.dayNote(for: morning)?.captures?.count, 2)
        let screenshot = try XCTUnwrap(restored.dayNote(for: morning)?.captures?.first { $0.entryKind == .screenshot })
        restored.removeCapture(screenshot.id, from: day.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: restored.attachmentURL(file).path), "Removing a screenshot deletes its file")
    }

    func testEditingOneEntryKeepsTheOthers() throws {
        let store = AppStore(rootURL: root)
        let morning = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!
        store.addNote(createdAt: morning, rawText: "one", cleanedText: "One.", duration: 1)
        let day = store.addNote(createdAt: morning.addingTimeInterval(30), rawText: "two", cleanedText: "Two.", duration: 1)
        var first = try XCTUnwrap(day.captures?.first)
        first.text = "One, edited."
        XCTAssertTrue(store.updateCapture(first, in: day.id))
        let restored = try XCTUnwrap(AppStore(rootURL: root).dayNote(for: morning))
        XCTAssertEqual(restored.displayText, "One, edited.\n\nTwo.")
        XCTAssertEqual(restored.captures?.first?.rawText, "one")
    }

    func testDeletingTheLastEntryRemovesTheEmptyDay() throws {
        let store = AppStore(rootURL: root)
        let day = store.addNote(rawText: "only", cleanedText: "", duration: 1)
        store.removeCapture(try XCTUnwrap(day.captures?.first?.id), from: day.id)
        XCTAssertTrue(store.notes.isEmpty)
    }

    func testDayExportSkipsReplacedDictations() {
        var note = VoiceNote(title: "", rawText: "", cleanedText: "", duration: 0)
        note.captures = []
        note.appendCaptures([NoteCapture(id: UUID(), createdAt: Date(), title: "", rawText: "raw", text: "Original.", duration: 1,
                                         sourceApplication: nil, sourceBundleIdentifier: nil)])
        note.editedText = "Rewritten."
        let migrated = note.migratedToTimeline()
        let markdown = DayNoteExport.markdown(migrated)
        XCTAssertTrue(markdown.contains("Rewritten."))
        XCTAssertFalse(markdown.contains("Original."))
        XCTAssertEqual(migrated.visibleCaptures.first?.rawText, "raw", "The written entry can still show the original transcript")
    }

    // MARK: - Dictation

    func testFinishingDoesNotWaitOutTheIdlePoll() async throws {
        let live = DictationLiveTranscriber(store: DictationRecoveryStore(root: root)) { _, _ in "" }
        live.start(UUID())
        try await Task.sleep(nanoseconds: 100_000_000)
        let started = Date()
        await live.finish()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2, "Stopping should not sit through the one-second section poll")
    }

    // MARK: - Flowbar

    func testFlowbarStaysCompactWithASlimIdleHandle() {
        for mode in [FlowbarMode.dictating, .processing("Transcribing"), .meetingSaving] {
            XCTAssertLessThanOrEqual(mode.width, 100)
        }
        XCTAssertLessThanOrEqual(FlowbarMode.meeting(paused: false).width, 130)
        XCTAssertLessThanOrEqual(FlowbarMode.idle.height, 6)
        XCTAssertGreaterThanOrEqual(FlowbarMode.idle.width, FlowbarMode.idle.height * 6)
        for mode in [FlowbarMode.idleExpanded, .dictating, .confirmation("Saved"), .meeting(paused: false)] {
            XCTAssertLessThan(FlowbarMode.idle.width, mode.width)
            XCTAssertLessThan(FlowbarMode.idle.height, mode.height)
        }
        XCTAssertGreaterThanOrEqual(FlowbarLayout.maxWidth, [FlowbarMode.idle, .idleExpanded, .dictating, .meeting(paused: true), .meeting(paused: false, expanded: true)].map(\.width).max()!)
        // Hovering a meeting reveals notes and screenshot buttons.
        XCTAssertGreaterThan(FlowbarMode.meeting(paused: false, expanded: true).width, FlowbarMode.meeting(paused: false).width)
    }

    func testLiveSquiggleGrowsWithTheVoiceAndMeetsTheMidline() {
        let size = CGSize(width: 60, height: 20)
        let quiet = FlowSquiggle.path(in: size, phase: 1.234, level: 0).boundingRect
        let loud = FlowSquiggle.path(in: size, phase: 1.234, level: 1).boundingRect
        XCTAssertGreaterThan(loud.height, quiet.height * 2)
        XCTAssertGreaterThan(quiet.height, 1, "Silence still shows a gentle wave")
        XCTAssertLessThanOrEqual(loud.maxY, size.height)
        XCTAssertGreaterThanOrEqual(loud.minY, 0)
    }

    func testVoiceFollowerRisesFastSettlesSlowlyAndRipples() {
        let follower = VoiceFollower()
        var time = 0.0
        follower.step(to: 0, at: time)
        for _ in 0..<3 { time += 1 / 60; follower.step(to: 0.6, at: time) }
        XCTAssertGreaterThan(follower.level(delay: 0), 0.6, "Speech reaches the line within a few frames")
        XCTAssertLessThan(follower.level(delay: 0.04), follower.level(delay: 0), "The ends still show the moment before")
        let phase = follower.phase
        for _ in 0..<3 { time += 1 / 60; follower.step(to: 0, at: time) }
        XCTAssertGreaterThan(follower.level(delay: 0), 0.4, "Falling silent eases off instead of snapping flat")
        XCTAssertGreaterThan(follower.phase, phase)
    }

    func testRenderFlowbarStates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        let states: [(String, FlowbarMode, FlowbarDock)] = [
            ("idle", .idle, .none), ("idle-right", .idle, .right), ("idle-left", .idle, .left),
            ("actions", .idleExpanded, .none), ("vertical", .idleExpanded, .right),
            ("listening", .dictating, .none), ("processing", .processing("Transcribing"), .none),
            ("meeting", .meeting(paused: false), .none), ("meeting-expanded", .meeting(paused: false, expanded: true), .none),
            ("meeting-vertical", .meeting(paused: false, expanded: true), .left),
            ("paused", .meeting(paused: true), .none), ("paused-expanded", .meeting(paused: true, expanded: true), .none)
        ]
        for (name, mode, dock) in states {
            let model = FlowbarModel()
            model.dock = dock
            let view = FlowbarView(controller: app, model: model).pill(mode)
            let host = NSHostingView(rootView: view.background(Color(white: dock == .right ? 0.055 : 0.85)))
            let length = mode.width + FlowbarLayout.inset * 2
            host.frame = model.vertical ? NSRect(x: 0, y: 0, width: 52, height: length) : NSRect(x: 0, y: 0, width: length, height: 52)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "/tmp/openscribe-flowbar-\(name).png"))
            XCTAssertGreaterThan(png.count, 500)
        }
        // The dictation line mid-word, driven through the same follower as a live voice.
        for (name, color, edge) in [("voice", FlowbarLayout.cream, FlowbarLayout.amber),
                                    ("voice-handsfree", FlowbarLayout.lockTint, FlowbarLayout.lockEdge)] {
            let voice = VoiceFollower()
            for frame in 0..<40 { voice.step(to: frame < 30 ? 0.55 : 0.8, at: Double(frame) / 60) }
            let line = Canvas { graphics, size in
                FlowSquiggle.glow(in: &graphics, size: size, time: 1, voice: voice, color: color, edge: edge)
            }
            .frame(width: FlowbarMode.dictating.width - 22, height: 22)
            .frame(width: FlowbarMode.dictating.width, height: FlowbarLayout.pillHeight)
            .background(Capsule().fill(FlowbarLayout.ink))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.095), lineWidth: 1))
            .padding(10)
            .background(Color(white: 0.85))
            let host = NSHostingView(rootView: line)
            host.frame = NSRect(x: 0, y: 0, width: FlowbarMode.dictating.width + 20, height: 52)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "/tmp/openscribe-flowbar-\(name).png"))
        }
    }

    func testMissedHoverExitAndReentry() async throws {
        let model = FlowbarModel()
        model.reconcilePointer(true)
        XCTAssertTrue(model.hovering)
        model.reconcilePointer(false)
        XCTAssertTrue(model.hovering, "Keep buttons open while the pointer briefly crosses a gap")
        model.reconcilePointer(true)
        try await Task.sleep(for: .milliseconds(430))
        XCTAssertTrue(model.hovering)
        model.reconcilePointer(false)
        try await Task.sleep(for: .milliseconds(430))
        XCTAssertFalse(model.hovering)
    }
}

@MainActor
final class SpeechUploadTests: XCTestCase {
    func testRecordingsShrinkToSixteenKilohertzBeforeUpload() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-48k-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000 * 2)!
        buffer.frameLength = buffer.frameCapacity
        for index in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][index] = Float(sin(Double(index) * 0.05) * 0.3) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let compact = try XCTUnwrap(SpeechUpload.compact(url))
        defer { try? FileManager.default.removeItem(at: compact) }
        let converted = try AVAudioFile(forReading: compact)
        XCTAssertEqual(converted.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(Double(converted.length) / 16_000, 2, accuracy: 0.05, "Duration is preserved")
        let before = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        let after = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: compact.path)[.size] as? Int)
        XCTAssertLessThan(after * 5, before, "Upload is several times smaller")
        XCTAssertNil(SpeechUpload.compact(compact), "Already-compact files are sent as is")
    }

    /// Press and hold, as it looks while you talk, after you let go, and in each line colour.
    func testRenderPressAndHoldAndLineColours() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        func speaking(_ line: FlowLineColor, handsFree: Bool = false) -> some View {
            let voice = VoiceFollower()
            for frame in 0..<40 { voice.step(to: frame < 30 ? 0.55 : 0.8, at: Double(frame) / 60) }
            let core = handsFree ? FlowbarLayout.lockTint : line.core, edge = handsFree ? FlowbarLayout.lockEdge : line.edge
            return Canvas { graphics, size in FlowSquiggle.glow(in: &graphics, size: size, time: 1, voice: voice, color: core, edge: edge) }
                .frame(width: FlowbarMode.dictating.width - 22, height: 22)
                .frame(width: FlowbarMode.dictating.width, height: FlowbarLayout.pillHeight)
                .background(Capsule().fill(FlowbarLayout.ink))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.095), lineWidth: 1))
                .shadow(color: .black.opacity(0.26), radius: 6, y: 2)
        }
        func write<V: View>(_ view: V, _ name: String, size: NSSize) throws {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(white: 0.85)))
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "/tmp/openscribe-hold-\(name).png"))
            XCTAssertGreaterThan(png.count, 500)
        }
        let words = "So the plan for Friday is to ship the offline read access first and keep editing for the next release"
        try write(VStack(spacing: 10) { LiveDictationText(text: words); speaking(FlowLineColor(preset: .ember)) }
            .environment(\.colorScheme, .dark), "talking", size: NSSize(width: 380, height: 190))
        try write(VStack(spacing: 10) { LiveDictationText(text: words); speaking(.init(preset: .ember), handsFree: true) }
            .environment(\.colorScheme, .dark), "handsfree", size: NSSize(width: 380, height: 190))
        let view = FlowbarView(controller: app, model: FlowbarModel())
        try write(view.pill(.processing("Transcribing")), "released", size: NSSize(width: 100, height: 52))
        try write(view.pill(.confirmation("Saved")), "saved", size: NSSize(width: 100, height: 52))
        for preset in FlowLineColor.Preset.allCases {
            let line = preset == .custom ? FlowLineColor(preset: .custom, custom: "#FF4FA3") : FlowLineColor(preset: preset)
            try write(speaking(line), "colour-\(preset.rawValue)", size: NSSize(width: 108, height: 52))
        }
        var line = FlowLineColor(preset: .ocean)
        let row = FlowSettingsRow(title: "Dictation line", symbol: "mic") {
            HStack(spacing: 14) {
                FlowLineColorPicker(line: Binding(get: { line }, set: { line = $0 }))
                FlowLinePreview(line: line)
            }
        }.padding(12).background(FlowTheme.surface)
        try write(row, "settings", size: NSSize(width: 620, height: 70))
    }
}
