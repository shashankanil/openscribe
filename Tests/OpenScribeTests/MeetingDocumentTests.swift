import AppKit
import OpenScribeContext
import OpenScribeInsights
import SwiftUI
import XCTest
@testable import OpenScribe

@MainActor
final class MeetingDocumentTests: XCTestCase {
    private func sample() -> MeetingRecord {
        var record = MeetingRecord(title: "Product planning", duration: 1874, status: .ready, settings: AppSettings())
        record.segments = [
            .init(id: "one", track: "microphone", start: 0, duration: 15, text: "old private text", rawText: "unfiltered private text"),
            .init(id: "two", track: "system", start: 16, duration: 15, text: "We should simplify the first run.")
        ]
        record.userNotes = "Check whether the new shortcut works on an external keyboard."
        record.summary = MeetingSummary(overview: [
            .init(text: "The team reviewed where new users get stuck during setup. Most people finished connecting their microphone, but missed the shortcut for their first recording.", sources: ["one"]),
            .init(text: "The next build will put a short practice recording directly in setup. The team will check whether that reduces support requests before expanding the rollout.", sources: ["two"])
        ], decisions: [.init(text: "Keep the practice step optional.", sources: ["two"])],
        actions: [.init(text: "Mira will test setup on Friday.", sources: ["two"])])
        return record
    }

    func testEditedDocumentPersistsAndWinsOverLateSummary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root.appendingPathComponent("Meetings"))
        let record = sample()
        try store.save(record)
        store.rename(record.id, to: " Renamed meeting ")
        store.rename(record.id, to: "  ")
        store.edit(record.id, \.userNotes, text: "Start")
        store.edit(record.id, \.userNotes, text: "Last keystroke")
        store.edit(record.id, \.editedSummary, text: "My revised summary")
        var latest = try XCTUnwrap(store.record(record.id))
        XCTAssertEqual(latest.userNotes, "Last keystroke")
        latest.agentSummary = "A delayed AI summary"
        try store.save(latest)
        store.flushAll()
        let restored = try XCTUnwrap(MeetingStore(root: store.root).record(record.id))
        XCTAssertEqual(restored.title, "Renamed meeting")
        XCTAssertTrue(restored.markdown.contains("My revised summary"))
        XCTAssertFalse(restored.markdown.contains("delayed AI"))
        let context = try XCTUnwrap(ContextLibrary.load(root: root).document(id: record.id.uuidString))
        XCTAssertEqual(context.summary, "## Summary\n\nMy revised summary")
        XCTAssertEqual(context.body, "Last keystroke")
        store.edit(record.id, \.editedSummary, text: nil)
        store.flushAll()
        XCTAssertTrue(try XCTUnwrap(MeetingStore(root: store.root).record(record.id)).markdown.contains("delayed AI"))
    }

    func testFailedRenameRemainsAvailableForRetry() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let record = sample()
        try store.save(record)
        let json = store.directory(for: record.id).appendingPathComponent("meeting.json")
        try files.removeItem(at: json)
        try files.createDirectory(at: json, withIntermediateDirectories: false)
        store.rename(record.id, to: "New name")
        XCTAssertNotNil(store.storageError)
        XCTAssertEqual(store.record(record.id)?.title, "New name")
        try files.removeItem(at: json)
        store.flushAll()
        XCTAssertNil(store.storageError)
        XCTAssertEqual(MeetingStore(root: root).record(record.id)?.title, "New name")
    }

    func testTranscriptEditPreservesNewSegmentsAndPreventsRecoveryOfRemovedText() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        var record = sample()
        let original = record.segments
        record.segments.append(.init(id: "new", track: "microphone", start: 31, duration: 5, text: "New live section"))
        try app.meetings.store.save(record)
        let workspace = app.intelligence.workspace(for: record.id)
        try workspace.prepare(transcript: .init(entries: [], duration: 31), context: .init(meetingTitle: record.title, meetingDate: .now), redactions: [:])
        try workspace.save(MeetingInsights())
        XCTAssertNotNil(app.intelligence.insights(for: record.id))
        try app.meetings.reviseTranscript(record.id, originals: original, replacements: ["one": "", "two": "Correction"])
        let restored = try XCTUnwrap(MeetingStore(root: app.meetings.store.root).record(record.id))
        XCTAssertEqual(restored.segments.map(\.text), ["", "Correction", "New live section"])
        XCTAssertNil(restored.segments.first?.rawText)
        XCTAssertEqual(restored.segments.first?.edited, true)
        XCTAssertEqual(MeetingEcho.clean(restored.segments), restored.segments)
        XCTAssertNil(restored.summary)
        XCTAssertFalse(restored.markdown.contains("private"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.transcriptJSON.path))
        XCTAssertNil(app.intelligence.insights(for: record.id))
        XCTAssertThrowsError(try app.meetings.reviseTranscript(record.id, originals: original, replacements: ["two": "Conflict"]))
    }

    func testNarrativeIncludesEveryTopicAndFollowUp() {
        var insights = MeetingInsights()
        insights.overview = "Planning update."
        insights.topics = [.init(id: "a", title: "Setup", summary: "We tested onboarding.", start: 0, end: 10),
                           .init(id: "b", title: "Launch", summary: "We reviewed timing.", start: 10, end: 60)]
        insights.actionItems = [.init(id: "t", text: "Test the release", owner: "Sam", due: "2026-12-20")]
        XCTAssertEqual(insights.document, "Planning update.\n\n### Setup\nWe tested onboarding.\n\n### Launch\nWe reviewed timing.\n\n### Action items\n- Test the release · Sam · \(DueDate.short("2026-12-20")!)")
    }

    func testFormattingAndRightSidePlacement() {
        XCTAssertEqual(MeetingBlock.task.toggled("### Plan\n- Estimate"), "- [ ] Plan\n- [ ] Estimate")
        XCTAssertEqual(MeetingBlock.task.toggled("- [ ] Plan\n- [ ] Estimate"), "Plan\nEstimate")
        XCTAssertEqual(MeetingBlock.heading.toggled(""), "### ")
        let screen = NSRect(x: -1800, y: -240, width: 1800, height: 1012)
        XCTAssertEqual(MeetingNotesPanel.expandedFrame(in: screen), NSRect(x: -900, y: -240, width: 900, height: 1012))
    }

    func testNativeEditorContinuesListsAndHandlesUnicodeSelections() throws {
        let view = MeetingTextArea(frame: NSRect(x: 0, y: 0, width: 320, height: 280))
        view.isRichText = false
        view.string = "🎧 Testing"
        view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
        var saved = ""
        view.onEdit = { saved = $0 }
        view.format(.task)
        XCTAssertEqual(saved, "- [ ] 🎧 Testing")
        view.setSelectedRange(NSRange(location: saved.utf16.count, length: 0))
        view.insertNewline(nil)
        XCTAssertEqual(saved, "- [ ] 🎧 Testing\n- [ ] ")
        view.insertNewline(nil)
        XCTAssertEqual(saved, "- [ ] 🎧 Testing\n")
        view.format(.heading)
        XCTAssertEqual(saved, "- [ ] 🎧 Testing\n### ")
    }

    func testPanelAndTranscriptAtSmallestSize() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        var record = sample()
        record.title = "A very long meeting name that should never push the controls away"
        record.userNotes = ""
        try app.meetings.store.save(record)
        let panel = MeetingNotesView(controller: app, meetings: app.meetings, meetingID: record.id, resize: {}, dismiss: {}, selection: MeetingPanelSelection())
        let transcript = TranscriptReader(controller: app, record: record).padding()
        for (name, content) in [("panel", AnyView(panel)), ("transcript", AnyView(transcript))] {
            let host = NSHostingController(rootView: content.background(FlowTheme.background))
            host.sizingOptions = []
            let view = host.view
            view.frame = NSRect(x: 0, y: 0, width: 320, height: 340)
            view.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.sizeThatFits(in: view.bounds.size).width, 320, name)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "/tmp/openscribe-small-\(name).png"))
        }
    }

    private var speakers: [MeetingInsights.TalkTime] {
        [
            .init(speakerId: "M2", name: nil, seconds: 126, share: 0.09),
            .init(speakerId: "M1", name: "Ravi", seconds: 350, share: 0.25),
            .init(speakerId: "S1", name: "Mira Sharma", seconds: 756, share: 0.54),
            .init(speakerId: "S2", name: "Samira Kaur", seconds: 168, share: 0.12)
        ]
    }

    func testTalkTimeRanksVoicesAndRecognizesUserWhenAnotherSpeakerLeads() {
        var insights = MeetingInsights()
        insights.schemaVersion = 1
        insights.talkTime = speakers
        let data = MeetingParticipation(record: sample(), insights: insights)
        XCTAssertFalse(data.estimated)
        XCTAssertEqual(data.rows.map(\.speakerId), ["S1", "M1", "S2", "M2"])
        XCTAssertEqual(data.leader, "S1")
        XCTAssertEqual(data.userID, "M1")
        XCTAssertEqual(data.label(data.rows[0]), "Mira Sharma")
        XCTAssertEqual(data.label(data.rows[3]), "Speaker M2")
        insights.talkTime[1].seconds = 756
        XCTAssertNil(MeetingParticipation(record: sample(), insights: insights).leader)
        insights.talkTime = [.init(speakerId: "M1", name: nil, seconds: 14, share: 1)]
        let solo = MeetingParticipation(record: sample(), insights: insights)
        XCTAssertEqual(solo.label(solo.rows[0]), "You")
        XCTAssertNil(solo.leader)
    }

    func testEstimateGroupsSourcesAndExcludesRemovedText() {
        var record = sample()
        record.systemLabel = "Remote team"
        record.segments[0].text = ""
        let data = MeetingParticipation(record: record, insights: nil)
        XCTAssertTrue(data.estimated)
        XCTAssertNil(data.userID)
        XCTAssertNil(data.leader)
        XCTAssertEqual(data.rows, [.init(speakerId: "system", name: "Remote team", seconds: 15, share: 1)])
        record.segments[1].text = "  \n"
        XCTAssertTrue(MeetingParticipation(record: record, insights: nil).rows.isEmpty)
    }

    func testOlderSummariesRecoverVoiceDetailWithoutResummarizing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        for measured in [false, true] {
            let record = sample()
            let workspace = app.intelligence.workspace(for: record.id)
            try FileManager.default.createDirectory(at: workspace.directory, withIntermediateDirectories: true)
            var insights = MeetingInsights()
            insights.talkTime = measured ? speakers : [
                .init(speakerId: "M1", name: nil, seconds: 15, share: 0.5),
                .init(speakerId: "S1", name: "Mira", seconds: 15, share: 0.5)
            ]
            try workspace.save(insights)
            let transcript = InsightsTranscript(entries: [], duration: 30, turns: measured
                ? [.init(speakerId: "S1", track: "system", start: 1, end: 15)] : [])
            try JSONEncoder().encode(transcript).write(to: workspace.transcriptJSON)
            let loaded = try XCTUnwrap(app.intelligence.insights(for: record.id))
            XCTAssertEqual(loaded.talkTimeIsEstimated, !measured)
            let data = MeetingParticipation(record: record, insights: loaded)
            XCTAssertEqual(data.estimated, !measured)
            XCTAssertEqual(data.rows.count, measured ? 4 : 2)
            if measured {
                app.intelligence.nameVoices(meetingID: record.id, changes: ["S1": "Mira"])
                XCTAssertEqual(workspace.loadInsights()?.talkTime.first { $0.speakerId == "S1" }?.name, "Mira")
            } else {
                XCTAssertEqual(data.rows.map(\.name), ["Microphone", "Mira · System audio"])
                XCTAssertNil(data.userID)
            }
        }
    }

    func testAcceptingNamesSavesOnceAndSkipsEstimatedTracks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        let record = sample()
        try app.meetings.store.save(record)
        let files = app.intelligence.workspace(for: record.id)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        var summary = MeetingInsights()
        summary.overview = "{S1} spoke to {S2}."
        summary.talkTime = ["S1", "S2"].map { .init(speakerId: $0, name: nil, seconds: 5, share: 0.5) }
        summary.talkTimeIsEstimated = true
        try files.save(summary)
        let revision = app.intelligence.insightsRevision
        let names = ["S1": "Ana", "S2": "Sam"]
        app.intelligence.nameVoices(meetingID: record.id, changes: names)
        XCTAssertEqual(app.intelligence.insightsRevision, revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.appendingPathComponent(".speaker-names.json").path))

        summary.talkTimeIsEstimated = false
        try files.save(summary)
        app.intelligence.nameVoices(meetingID: record.id, changes: names)
        XCTAssertEqual(app.intelligence.insightsRevision, revision + 1)
        XCTAssertEqual(files.loadInsights()?.talkTime.map(\.name), ["Ana", "Sam"])
        XCTAssertEqual(app.meetings.store.record(record.id)?.agentSummary, "Ana spoke to Sam.")
        app.intelligence.nameVoices(meetingID: record.id, changes: ["S1": nil])
        XCTAssertEqual(app.intelligence.insights(for: record.id)?.overview, "Speaker 1 spoke to Sam.")
    }

    func testSummaryPeopleUseTalkTimeNamesAndColours() {
        var insights = MeetingInsights()
        insights.schemaVersion = 1
        insights.talkTime = speakers
        let people = MeetingPeople(record: sample(), insights: insights)
        // Decisions arrive as speaker IDs, sometimes mixed with names the model already resolved.
        XCTAssertEqual(people.names(["S1", "M1", "M2", "Ravi", "Bob"]), ["Mira Sharma", "Ravi", "Speaker M2", "Bob"])
        XCTAssertEqual(people.name("samira kaur"), "Samira Kaur")
        XCTAssertEqual(people.color("S1"), InsightsStyle.speakerPalette[0])
        XCTAssertEqual(people.color("Ravi"), InsightsStyle.speakerPalette[1])
        XCTAssertEqual(people.color("Bob"), FlowTheme.accent)
    }

    func testNewSummariesCallVoicesSpeakerAndKeepGuessesApart() {
        var insights = MeetingInsights()
        insights.talkTime = speakers
        insights.talkTime[3].name = nil
        insights.speakers = [.init(speakerId: "S2", name: "Samira", confidence: 0.9, evidence: "Addressed by name")]
        let data = MeetingParticipation(record: sample(), insights: insights)
        XCTAssertEqual(data.rows.map(data.label), ["Mira Sharma", "Ravi", "Speaker 2", "Speaker 4"])
        XCTAssertEqual(data.guesses, ["S2": "Samira"])
        XCTAssertNil(data.userID, "two people shared the microphone")
        insights.talkTime.removeFirst()
        XCTAssertEqual(MeetingParticipation(record: sample(), insights: insights).userID, "M1")
    }

    func testOutlineGroupsDiscussionsAndKeepsOlderSummariesWhole() {
        var insights = MeetingInsights()
        insights.topics = [
            .init(id: "a", title: "Rollout", summary: "", start: 0, end: 60),
            .init(id: "b", title: "Lunch", summary: "Pizza.", start: 60, end: 90),
            .init(id: "c", title: "Refund delays", summary: "", start: 90, end: 200)
        ]
        let old = MeetingOutline(record: sample(), insights: insights)
        XCTAssertEqual(old.sections.map(\.title), ["Rollout", "Lunch", "Refund delays"])
        XCTAssertEqual(old.title, "What was discussed")
        XCTAssertFalse(old.hasGroups)
        XCTAssertEqual(old.sections[1].update, "Pizza.")
        insights.groupBy = "project"
        insights.groups = [.init(id: "g", title: "Checkout", update: "At 50%.")]
        insights.topics[0].groupId = "g"
        insights.topics[2].groupId = "g"
        let new = MeetingOutline(record: sample(), insights: insights)
        XCTAssertEqual(new.sections.map(\.title), ["Checkout", "Lunch"])
        XCTAssertEqual(new.sections[0].seconds, 170)
        XCTAssertEqual(new.section(topicID: nil, at: 100)?.title, "Checkout")
        XCTAssertEqual(new.section(topicID: "b", at: 100)?.title, "Lunch")
        XCTAssertEqual(new.title, "Project updates")
        let parts = new.splitAtDiscussions([.init(speakerId: "S1", track: "system", start: 55, end: 100)])
        XCTAssertEqual(parts.map { $0.end - $0.start }, [5, 30, 10])
        XCTAssertEqual(parts.map { new.section(topicID: nil, at: $0.start)?.title }, ["Checkout", "Lunch", "Checkout"])
    }

    func testPassagesStartAtEachDiscussion() {
        let segments = (0..<4).map { MeetingSegment(id: "\($0)", track: "system", start: Double($0 * 10), duration: 10, text: "Part \($0).") }
        XCTAssertEqual(MeetingTranscript.passages(segments).map(\.segmentIDs), [["0", "1", "2", "3"]])
        XCTAssertEqual(MeetingTranscript.passages(segments, breaks: [0, 30]).map(\.segmentIDs), [["0", "1", "2"], ["3"]])
    }

    func testDocumentLayoutAtCompactAndWideWidths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        app.workspaceSection = .meetings
        let record = sample()
        try app.meetings.store.save(record)
        var insights = MeetingInsights()
        insights.talkTime = speakers
        insights.overview = record.summary?.overview.first?.text
        insights.topics = [
            .init(id: "setup", title: "First recording", summary: "New users connected their microphones but struggled to find their first shortcut.", start: 0, end: 312, sentiment: .mixed),
            .init(id: "practice", title: "Practice step", summary: "A practice step will let people test the shortcut during setup. The team agreed to keep it optional.", start: 312, end: 760, sentiment: .agreement),
            .init(id: "support", title: "Support trends", summary: "Support requests will guide the next round of improvements.", start: 760, end: 1420, sentiment: .neutral),
            .init(id: "launch", title: "Release plan", summary: "The first build will go out on Friday.", start: 1420, end: 1874, sentiment: .positive)
        ]
        insights.actionItems = [.init(id: "a", text: "Test setup with the new practice step", owner: "Mira", dueText: "Friday", topicId: "practice", at: 422)]
        insights.decisions = [.init(id: "d", text: "Keep the practice step optional.", topicId: "practice", at: 495)]
        let workspace = app.intelligence.workspace(for: record.id)
        try FileManager.default.createDirectory(at: workspace.directory, withIntermediateDirectories: true)
        try workspace.save(insights)
        for width in [900, 1040, 1380] {
            let view = NSHostingView(rootView: MainWorkspaceView(controller: app))
            view.appearance = NSAppearance(named: width == 1040 ? .darkAqua : .aqua)
            view.frame = NSRect(x: 0, y: 0, width: width, height: 700)
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "/tmp/openscribe-document-\(width).png"))
            XCTAssertEqual(view.bounds.width, CGFloat(width))
            XCTAssertGreaterThan(png.count, 1000)
        }
    }
}
