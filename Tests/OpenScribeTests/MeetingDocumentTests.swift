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

    func testVoicesAreNamedBeforeTheSummaryExists() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root), record = sample()
        let context = InsightsContext(meetingTitle: "", meetingDate: Date(), speakers: [.init(id: "S2", track: "system", knownName: "Mira")])
        func people(_ turns: [SpeakerTurn]) throws -> MeetingParticipation {
            try app.intelligence.workspace(for: record.id).prepare(transcript: .init(entries: [], duration: 30, turns: turns), context: context, redactions: [:])
            return MeetingParticipation(record: record, insights: app.intelligence.voices(for: record.id, in: app.intelligence.transcript(for: record.id)))
        }
        let known = try people([.init(speakerId: "S1", track: "system", start: 0, end: 20), .init(speakerId: "S2", track: "system", start: 20, end: 30)])
        XCTAssertFalse(known.estimated)
        XCTAssertEqual(known.rows.map(known.label), ["Speaker 1", "Mira"])
        XCTAssertTrue(try people([]).estimated, "without separated voices the page keeps naming the audio source")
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

    func testPassagesFollowVoicesAndDiscussions() {
        let segments = (0..<4).map { MeetingSegment(id: "\($0)", track: "system", start: Double($0 * 10), duration: 10, text: "Part \($0).") }
        let turns = [("S1", 0.0), ("S2", 20.0)].map { SpeakerTurn(speakerId: $0, track: "system", start: $1, end: $1 + 20) }
        XCTAssertEqual(MeetingTranscript.passages(segments).map(\.segmentIDs), [["0", "1", "2", "3"]])
        XCTAssertEqual(MeetingTranscript.passages(segments, breaks: [0, 30]).map(\.segmentIDs), [["0", "1", "2"], ["3"]])
        XCTAssertEqual(MeetingTranscript.passages(segments, turns: turns).map(\.voices), [["S1"], ["S2"]])
        XCTAssertEqual(MeetingTranscript.passages(segments, turns: turns, breaks: [0, 30]).map(\.segmentIDs), [["0", "1"], ["2"], ["3"]])
    }

    private let mixedTurns = [SpeakerTurn(speakerId: "S1", track: "system", start: 0, end: 14), .init(speakerId: "S2", track: "system", start: 14.2, end: 30)]

    /// Ten seconds from 0:10; Speaker 2 takes over at 0:14.
    private func mixed(_ starts: [Double]? = [0, 1, 2, 4.5, 5, 6]) -> MeetingSegment {
        MeetingSegment(id: "a", track: "system", start: 10, duration: 10, text: "Is it ready? Yes, it is.", wordStarts: starts)
    }

    func testSectionDividesWhereTheVoiceChanges() {
        let parts = MeetingTranscript.passages([mixed()], turns: mixedTurns)
        XCTAssertEqual(parts.map(\.text), ["Is it ready?", "Yes, it is."])
        XCTAssertEqual(parts.map(\.voices), [["S1"], ["S2"]])
        XCTAssertEqual(parts.map(\.start), [10, 14.5])
        XCTAssertEqual(Set(parts.map(\.id)).count, 2)
        let entries = MeetingTranscript.entries(mixed(), turns: mixedTurns)
        XCTAssertEqual(entries.map(\.id), ["a", "a"])
        XCTAssertEqual(entries.map(\.speakerId), ["S1", "S2"])
        XCTAssertEqual(entries.map(\.end), [14.5, 20])
    }

    func testMixedSectionWithoutWordTimesNamesEveryone() throws {
        for starts in [nil, [0, 1]] as [[Double]?] {
            let passages = MeetingTranscript.passages([mixed(starts)], turns: mixedTurns)
            XCTAssertEqual(passages.map(\.voices), [["S1", "S2"]])
            XCTAssertEqual(passages.map(\.text), ["Is it ready? Yes, it is."])
        }
        let short = [mixedTurns[0], SpeakerTurn(speakerId: "S2", track: "system", start: 14.2, end: 14.9)]
        XCTAssertEqual(MeetingTranscript.passages([mixed(nil)], turns: short).map(\.voices), [["S1", "S2"]], "a short reply is named too")
        // A meeting saved before word times existed.
        let old = try JSONDecoder().decode(MeetingSegment.self, from: Data(#"{"id":"a","track":"system","start":10,"duration":10,"text":"Is it ready?"}"#.utf8))
        XCTAssertNil(old.wordStarts)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("wordStarts"))
    }

    func testSentenceStaysWithTheVoiceThatSaysMostOfIt() {
        // The voice change is heard a little late, inside Speaker 2's sentence.
        let turns = [SpeakerTurn(speakerId: "S1", track: "system", start: 0, end: 2.6), .init(speakerId: "S2", track: "system", start: 2.6, end: 9)]
        func parts(_ starts: [Double]?, _ turns: [SpeakerTurn]) -> [SpokenWords.Part] {
            SpokenWords.parts("Shall we? Yes, on Monday.", start: 0, end: 10, starts: starts, turns: turns)
        }
        let divided = parts([0, 1, 2.4, 3, 4], turns)
        XCTAssertEqual(divided.map(\.text), ["Shall we?", "Yes, on Monday."])
        XCTAssertEqual(divided.map(\.voices), [["S1"], ["S2"]])
        // Words in a gap go to the nearest voice.
        XCTAssertEqual(parts([0, 1, 9.4, 9.5, 9.6], turns).map(\.voices), [["S1"], ["S2"]])
        XCTAssertEqual(parts(nil, turns).map(\.voices), [["S1", "S2"]])
        XCTAssertEqual(parts(nil, [turns[1], .init(speakerId: "S1", track: "system", start: 0, end: 0.4)]).map(\.voices), [["S1", "S2"]], "Everyone heard is named when the words can't be divided")
        XCTAssertEqual(parts(nil, []).map(\.voices), [[]])
        // "Mr." doesn't end a sentence, so the name after it isn't given to the next voice.
        let titled = SpokenWords.parts("Thank you, Mr. Robertson. My pleasure.", start: 0, end: 10, starts: [0, 1, 2.2, 2.7, 4, 5], turns: turns)
        XCTAssertEqual(titled.map(\.text), ["Thank you, Mr. Robertson.", "My pleasure."])
        // Two people talking over each other for a whole sentence: the same answer every time.
        let together = ["S4", "S2", "S3", "S1"].map { SpeakerTurn(speakerId: $0, track: "system", start: 0, end: 9) }
        for _ in 0..<20 { XCTAssertEqual(parts([0, 1, 2.4, 3, 4], together).map(\.voices), [["S1"]]) }
    }

    func testEditedPartKeepsItsVoiceAndLeavesTheOthersAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), controller = MeetingController(store: store)
        func edited(_ drafts: [String: String]) throws -> [MeetingTranscriptPassage] {
            var record = MeetingRecord(title: "Edit", settings: AppSettings())
            record.segments = [mixed()]
            try store.save(record)
            let parts = MeetingTranscript.parts(mixed(), turns: mixedTurns)
            try controller.reviseTranscript(record.id, originals: parts.map(\.segment), replacements: drafts, turns: mixedTurns)
            return MeetingTranscript.passages(try XCTUnwrap(store.record(record.id)).segments, turns: mixedTurns)
        }
        let first = try edited(["a": "Is the new release finally ready to go out?"])
        XCTAssertEqual(first.map(\.text), ["Is the new release finally ready to go out?", "Yes, it is."])
        XCTAssertEqual(first.map(\.voices), [["S1"], ["S2"]])
        let both = try edited(["a": "Nothing alike.", "a#3": "Completely different words here."])
        XCTAssertEqual(both.map(\.text), ["Nothing alike.", "Completely different words here."])
        XCTAssertEqual(both.map(\.voices), [["S1"], ["S2"]])
        let one = try edited(["a": ""])
        XCTAssertEqual(one.map(\.text), ["Yes, it is."])
        XCTAssertEqual(one.map(\.voices), [["S2"]])
        XCTAssertTrue(try edited(["a": "", "a#3": ""]).isEmpty)
        // New punctuation would divide the section differently, or not at all.
        for drafts in [["a": "Is it ready"], ["a": "Is it. Ready. So. Tell. Me."], ["a#3": "Yes. It. Is"]] {
            XCTAssertEqual(try edited(drafts).map(\.voices), [["S1"], ["S2"]], "\(drafts)")
        }
    }

    func testEditingAgainKeepsTheVoiceAndItsAudio() throws {
        // Speaker 2's short "Yes." is followed straight away by Speaker 3.
        let turns = [SpeakerTurn(speakerId: "S1", track: "system", start: 0, end: 2), .init(speakerId: "S2", track: "system", start: 2, end: 2.3),
                     .init(speakerId: "S3", track: "system", start: 2.3, end: 10)]
        var segment = MeetingSegment(id: "a", track: "system", start: 0, duration: 10, text: "Ready? Yes. Let's begin with the new plan.",
                                     wordStarts: [0, 2, 2.3, 3, 4, 5, 8, 9])
        func edit(_ part: Int, _ text: String) throws {
            let parts = MeetingTranscript.parts(segment, turns: turns)
            segment = try XCTUnwrap(MeetingTranscript.edited(segment, drafts: [parts[part].id: text], turns: turns))
        }
        try edit(2, "new plan.")
        XCTAssertEqual(MeetingTranscript.parts(segment, turns: turns).map(\.words.start), [0, 2, 2.3], "the part still covers the words that were cut")
        try edit(2, "")
        XCTAssertEqual(segment.removedAudio, [2.3...10])
        XCTAssertEqual(MeetingTranscript.parts(segment, turns: turns).map(\.words.voices), [["S1"], ["S2"]], "the last words don't move to the removed voice")
    }

    func testTimesThatDontMatchTheWordsAreIgnoredWhenEditing() throws {
        let segment = mixed([0, 1]), one = [mixedTurns[0]]
        let part = try XCTUnwrap(MeetingTranscript.parts(segment, turns: one).first)
        let edited = try XCTUnwrap(MeetingTranscript.edited(segment, drafts: ["a": "Is it done?"], turns: one))
        XCTAssertEqual(edited.text, "Is it done?")
        XCTAssertNil(edited.wordStarts)
    }

    func testAgentReadsTheVoicesShownInTheTranscript() {
        // Speaker 1 is heard for longer, but every sentence with a time was said by Speaker 2.
        var late = mixed([6, 6.5, 7, 7.5, 8, 8.5])
        late.duration = 9
        let turns = [SpeakerTurn(speakerId: "S1", track: "system", start: 10, end: 15.5), .init(speakerId: "S2", track: "system", start: 15.5, end: 19)]
        for segment in [late, mixed(), mixed(nil)] {
            let shown = MeetingTranscript.passages([segment], turns: turns)
            let read = InsightsTranscript(entries: MeetingTranscript.entries(segment, turns: turns), duration: 30, turns: turns).assigningSpeakers()
            XCTAssertEqual(read.entries.map(\.voices), shown.map(\.voices))
            for (line, passage) in zip(read.markdown.components(separatedBy: "\n").filter { $0.hasPrefix("[") }, shown) {
                XCTAssertTrue(line.contains(") \(passage.voices.joined(separator: ", ")): \(passage.text)"), line)
            }
        }
        let shared = InsightsTranscript(entries: MeetingTranscript.entries(mixed(nil), turns: turns), duration: 30, turns: turns).assigningSpeakers()
        XCTAssertNil(shared.entries[0].speakerId, "nobody is picked when the words can't be divided")
        XCTAssertTrue(shared.markdown.contains("voices: S1"))
    }

    func testTranscriptKeepsItsSpeakersAfterAnEdit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppController(rootURL: root)
        var record = MeetingRecord(title: "Edit", settings: AppSettings())
        record.segments = [mixed()]
        try app.meetings.store.save(record)
        let files = app.intelligence.workspace(for: record.id)
        try files.prepare(transcript: .init(entries: MeetingTranscript.entries(mixed(), turns: mixedTurns), duration: 30, turns: mixedTurns),
                          context: .init(meetingTitle: "", meetingDate: .now), redactions: [:])
        var summary = MeetingInsights()
        summary.talkTime = [.init(speakerId: "S1", name: "Ana", seconds: 14, share: 0.5), .init(speakerId: "S2", name: nil, seconds: 14, share: 0.5)]
        try files.save(summary)
        for text in ["Is that ready?", "Is this ready?"] { // The second edit has no summary to read from.
            let parts = MeetingTranscript.parts(try XCTUnwrap(app.meetings.store.record(record.id)).segments[0], turns: mixedTurns)
            try app.meetings.reviseTranscript(record.id, originals: [parts[0].segment], replacements: [parts[0].id: text], turns: mixedTurns)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.transcriptJSON.path))
            let spoken = app.intelligence.transcript(for: record.id)
            XCTAssertEqual(spoken?.turns, mixedTurns)
            XCTAssertEqual(spoken?.entries, [], "none of the old text is kept")
            XCTAssertEqual(app.intelligence.voices(for: record.id, in: spoken)?.talkTime.first { $0.speakerId == "S1" }?.name, "Ana")
        }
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
