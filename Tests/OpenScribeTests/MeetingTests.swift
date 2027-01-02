import AVFoundation
import XCTest
@testable import OpenScribe
import OpenScribeInsights

@MainActor
final class MeetingTests: XCTestCase {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("meeting-tests-\(UUID())") }

    private func addAudio(store: MeetingStore, record: MeetingRecord, count: Int = 2) throws -> [MeetingSegment] {
        let directory = store.directory(for: record.id).appendingPathComponent("part/microphone")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        for i in 0..<8_000 { buffer.floatChannelData![0][i] = 0.1 }
        let chunks = AudioChunkStore(chunkDuration: 1)
        try chunks.begin(format: format, directoryURL: directory)
        for i in 0..<count { chunks.append(buffer, at: Double(i * 3)) }
        _ = chunks.finish()
        return try store.audioChunks(for: record.id)
    }

    /// One-second sections of a 440 Hz tone on `track`, starting at each of `starts`.
    private func addTone(store: MeetingStore, record: MeetingRecord, track: String, starts: [Double]) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        for i in 0..<8_000 { buffer.floatChannelData![0][i] = 0.3 * Float(sin(2 * Double.pi * 440 * Double(i) / 8_000)) }
        let chunks = AudioChunkStore(chunkDuration: 1)
        try chunks.begin(format: format, directoryURL: store.directory(for: record.id).appendingPathComponent("part/\(track)"))
        for start in starts { chunks.append(buffer, at: start) }
        _ = chunks.finish()
    }

    private func loudness(_ url: URL, from start: Double, to end: Double) throws -> Float {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        file.framePosition = AVAudioFramePosition(start * rate)
        let count = AVAudioFrameCount((end - start) * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        try file.read(into: buffer, frameCount: count)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        return (samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count))).squareRoot()
    }

    func testSharedAudioSilencesRemovedPassagesOnEveryTrack() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var record = MeetingRecord(title: "Planning", settings: AppSettings())
        try store.save(record)
        // Without headphones the microphone hears the other side too, 40 ms late. The second sections overlap
        // the first by 0.6 s (clock drift adds up over a long meeting), so they play from 1.0 s and 1.04 s.
        try addTone(store: store, record: record, track: "system", starts: [0, 0.4, 3])
        try addTone(store: store, record: record, track: "microphone", starts: [0.04, 0.44, 3.04])
        let chunks = try store.audioChunks(for: record.id)
        XCTAssertEqual(chunks.count, 6)
        // The other side's second passage was removed from the transcript; the other sections aren't transcribed yet.
        var removed = try XCTUnwrap(chunks.first { $0.track == "system" && abs($0.start - 0.4) < 0.01 })
        removed.text = ""
        removed.edited = true
        record.segments = [removed]
        let audio = try await MeetingShareAudio.export(record, chunks: chunks, directory: store.directory(for: record.id))
        defer { try? FileManager.default.removeItem(at: audio) }
        XCTAssertLessThan(try loudness(audio, from: 1.05, to: 2.02), 0.01, "the microphone's copy of a removed passage is silent too, where it plays")
        XCTAssertGreaterThan(try loudness(audio, from: 3.2, to: 3.8), 0.05, "sections not transcribed yet are still shared")
    }

    func testSharedAudioSilencesOnePersonsRemovedWords() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var record = MeetingRecord(title: "Planning", settings: AppSettings())
        try store.save(record)
        try addTone(store: store, record: record, track: "system", starts: [0, 1, 2, 3, 4, 5, 6, 7])
        try addTone(store: store, record: record, track: "microphone", starts: [0.04, 1.04, 2.04, 3.04, 4.04])
        // One section in which Speaker 2 takes over at 3 s.
        let turns = [SpeakerTurn(speakerId: "S1", track: "system", start: 0, end: 3), .init(speakerId: "S2", track: "system", start: 3, end: 6)]
        record.segments = [.init(id: "a", track: "system", start: 0, duration: 6, text: "Is it ready? Yes, it is.", wordStarts: [0, 1, 2, 3, 4, 5]),
                           .init(id: "b", track: "system", start: 6, duration: 2, text: "Good.")]
        try store.save(record)
        let controller = MeetingController(store: store)
        let parts = MeetingTranscript.parts(record.segments[0], turns: turns)
        try controller.reviseTranscript(record.id, originals: [record.segments[0]], replacements: [parts[1].id: ""], turns: turns)
        let saved = try XCTUnwrap(MeetingStore(root: root).record(record.id))
        XCTAssertEqual(saved.segments[0].text, "Is it ready?")
        XCTAssertEqual(saved.segments[0].removedAudio, [3...6])
        let audio = try await MeetingShareAudio.export(saved, chunks: try store.audioChunks(for: record.id), directory: store.directory(for: record.id))
        defer { try? FileManager.default.removeItem(at: audio) }
        XCTAssertGreaterThan(try loudness(audio, from: 0.3, to: 2.4), 0.05, "the other person is still heard")
        XCTAssertLessThan(try loudness(audio, from: 2.8, to: 5.5), 0.01, "removed words are silent on both tracks")
        XCTAssertGreaterThan(try loudness(audio, from: 6.6, to: 7.8), 0.05)
    }

    func testOlderMeetingsLoadWithoutNewLabelsAndOptions() throws {
        let record = MeetingRecord(title: "Legacy meeting", settings: AppSettings())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        for key in ["microphoneLabel", "systemLabel", "liveTranscription", "summarizeOnStop"] { object.removeValue(forKey: key) }
        let restored = try JSONDecoder().decode(MeetingRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(restored.id, record.id)
        XCTAssertEqual(restored.microphoneLabel, "Microphone")
        XCTAssertEqual(restored.systemLabel, "System audio")
        XCTAssertTrue(restored.summarizeOnStop)
        XCTAssertNil(restored.liveTranscription)
    }

    func testRestartRecoversTimelineAndCompletedSegments() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var record = MeetingRecord(title: "Planning", settings: AppSettings())
        try store.save(record)
        let chunks = try addAudio(store: store, record: record)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks.map(\.start), [0, 3])
        record.segments = [try XCTUnwrap(chunks.first)]
        record.segments[0].text = "Already processed"
        record.status = .transcribing
        try store.save(record)
        let restored = MeetingStore(root: root)
        XCTAssertEqual(restored.record(record.id)?.status, .interrupted)
        XCTAssertEqual(restored.record(record.id)?.segments.first?.text, "Already processed")
        XCTAssertEqual(try restored.audioChunks(for: record.id).count, 2)
    }

    func testLiveTranscriptionWaitsForClosedWAVAndCheckpointsBeforeStop() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var settings = AppSettings()
        settings.speechProvider = .openAI
        settings.speechBaseURL = "https://meeting.test/v1"
        let record = MeetingRecord(title: "Live meeting", settings: settings)
        try store.save(record)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000))
        buffer.frameLength = 4_000
        for i in 0..<4_000 { buffer.floatChannelData![0][i] = 0.1 }
        let audio = AudioChunkStore(chunkDuration: 1)
        try audio.begin(format: format, directoryURL: store.directory(for: record.id).appendingPathComponent("part/microphone"))
        MeetingURLProtocol.uploads = 0
        URLProtocol.registerClass(MeetingURLProtocol.self)
        defer { URLProtocol.unregisterClass(MeetingURLProtocol.self) }
        let controller = MeetingController(store: store, speechKey: { "test" }, languageKey: { "test" })
        audio.append(buffer)
        let beforeClose = try await controller.transcribeNextCompletedChunk(record.id)
        XCTAssertFalse(beforeClose)
        XCTAssertEqual(MeetingURLProtocol.uploads, 0)
        audio.append(buffer)
        let afterClose = try await controller.transcribeNextCompletedChunk(record.id)
        XCTAssertTrue(afterClose)
        XCTAssertEqual(store.record(record.id)?.status, .recording)
        XCTAssertEqual(MeetingStore(root: root).record(record.id)?.segments.count, 1)
        audio.append(buffer)
        let pending = try await controller.transcribeNextCompletedChunk(record.id)
        XCTAssertFalse(pending)
        _ = audio.finish()
        controller.process(record.id, summarizeResult: false)
        await controller.waitUntilIdle()
        XCTAssertEqual(store.record(record.id)?.segments.count, 2)
        XCTAssertEqual(store.record(record.id)?.status, .ready)
        XCTAssertEqual(MeetingURLProtocol.uploads, 2, "Stop must upload only the final partial chunk, not earlier completed chunks")
        XCTAssertNil(store.record(record.id)?.summary)
    }

    func testFailedSectionDoesNotLoseLaterTextAndRetrySkipsCompletedSections() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var settings = AppSettings()
        settings.speechProvider = .openAI
        settings.speechBaseURL = "https://meeting.test/v1"
        let record = MeetingRecord(title: "Unreliable connection", settings: settings)
        try store.save(record)
        _ = try addAudio(store: store, record: record)
        MeetingURLProtocol.uploads = 0
        MeetingURLProtocol.failuresRemaining = 3
        URLProtocol.registerClass(MeetingURLProtocol.self)
        defer { URLProtocol.unregisterClass(MeetingURLProtocol.self); MeetingURLProtocol.failuresRemaining = 0 }
        let controller = MeetingController(store: store, speechKey: { "test" }, languageKey: { "test" })
        controller.process(record.id, summarizeResult: false)
        await controller.waitUntilIdle()
        XCTAssertEqual(store.record(record.id)?.status, .failed)
        XCTAssertEqual(store.record(record.id)?.segments.count, 1, "A failed section must not prevent later sections being saved")
        XCTAssertEqual(MeetingURLProtocol.uploads, 4)
        controller.process(record.id, summarizeResult: false)
        await controller.waitUntilIdle()
        XCTAssertEqual(store.record(record.id)?.status, .ready)
        XCTAssertEqual(store.record(record.id)?.segments.count, 2)
        XCTAssertEqual(MeetingURLProtocol.uploads, 5, "Retry should upload only the missing section")
    }

    func testCorruptManifestIsPreservedAndReported() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("meeting.json")
        let invalid = Data("bad json".utf8)
        try invalid.write(to: url)
        let store = MeetingStore(root: root)
        XCTAssertNotNil(store.storageError)
        XCTAssertEqual(try Data(contentsOf: url), invalid)
    }

    func testAudioPathCannotEscapeMeeting() {
        let store = MeetingStore(root: root())
        defer { try? FileManager.default.removeItem(at: store.root) }
        XCTAssertNil(store.audioURL(meetingID: UUID(), relativePath: "../../private.wav"))
        XCTAssertNil(store.audioURL(meetingID: UUID(), relativePath: "meeting.json"))
    }

    private func segments() -> [MeetingSegment] {
        [MeetingSegment(id: "S1/microphone/chunk-00000.wav", track: "microphone", start: 0, duration: 15, text: "We ship Friday."),
         MeetingSegment(id: "S1/system/chunk-00001.wav", track: "system", start: 75, duration: 15, text: "Priya owns the beta.")]
    }

    func testSummaryParsingToleratesCommonModelReplies() throws {
        // Prose around the JSON, a bare-string point, and citations by file name and timestamp.
        let reply = """
        Here is the summary:
        ```json
        {"overview":[{"text":"Release timing","sources":["S1/microphone/chunk-00000.wav"]}],
         "decisions":["Ship on Friday"],
         "actions":[{"text":"Priya runs the beta","owner":"Priya","sources":["chunk-00001.wav"]},
                    {"text":"Book a venue","sources":["[01:15]"]}]}
        ```
        """
        let summary = try MeetingSummary.parse(reply, segments: segments())
        XCTAssertEqual(summary.overview.map(\.sources), [["S1/microphone/chunk-00000.wav"]])
        XCTAssertEqual(summary.actions.map(\.sources), [["S1/system/chunk-00001.wav"], ["S1/system/chunk-00001.wav"]])
        XCTAssertEqual(summary.decisions, [], "When the model cites, an uncited point is dropped rather than failing everything")
    }

    func testSummaryWithoutAnyCitationsKeepsItsPoints() throws {
        let summary = try MeetingSummary.parse(#"{"overview":["We ship Friday"],"decisions":[],"actions":[{"text":"Priya owns the beta"}]}"#,
                                               segments: segments())
        XCTAssertEqual(summary.overview, [.init(text: "We ship Friday", sources: [])])
        XCTAssertEqual(summary.actions.map(\.text), ["Priya owns the beta"])
        XCTAssertThrowsError(try MeetingSummary.parse("Sorry, I can't help with that.", segments: segments()))
        let unknown = try MeetingSummary.parse(#"{"overview":[{"text":"Made up","sources":["nope"]},{"text":"Real","sources":["S1/microphone/chunk-00000.wav"]}]}"#,
                                               segments: segments())
        XCTAssertEqual(unknown.overview.map(\.text), ["Real"])
    }

    @MainActor
    func testSummariesUseTheCurrentLanguageModel() {
        let controller = MeetingController(store: MeetingStore(root: root()), credentialRootURL: root())
        var recorded = AppSettings()
        recorded.languageModelProvider = .openAI
        recorded.languageModel = "old-model"
        let record = MeetingRecord(title: "Planning", settings: recorded)
        var now = AppSettings()
        now.languageModelProvider = .anthropic
        now.languageModelBaseURL = LanguageModelProvider.anthropic.defaultBaseURL
        now.languageModel = "claude-new"
        controller.currentSettings = { now }
        let used = controller.summarySettings(for: record)
        XCTAssertEqual(used.languageModelProvider, .anthropic)
        XCTAssertEqual(used.languageModel, "claude-new")
        XCTAssertEqual(used.languageModelBaseURL, LanguageModelProvider.anthropic.defaultBaseURL)
    }

    func testProcessingResumesOnlyMissingChunksAndExportsEvidence() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var settings = AppSettings()
        settings.speechProvider = .openAI
        settings.speechBaseURL = "https://meeting.test/v1"
        settings.languageModelProvider = .openAI
        settings.languageModelBaseURL = "https://meeting.test/v1"
        var record = MeetingRecord(title: "Planning", settings: settings)
        try store.save(record)
        let chunks = try addAudio(store: store, record: record)
        record.segments = [try XCTUnwrap(chunks.first)]
        record.segments[0].text = "We will ship Friday."
        record.status = .failed
        try store.save(record)
        MeetingURLProtocol.summary = MeetingSummary(overview: [.init(text: "Release planning", sources: [chunks[0].id])], decisions: [.init(text: "Ship Friday", sources: [chunks[0].id])], actions: [])
        MeetingURLProtocol.uploads = 0
        URLProtocol.registerClass(MeetingURLProtocol.self)
        defer { URLProtocol.unregisterClass(MeetingURLProtocol.self) }
        let controller = MeetingController(store: store, speechKey: { "test" }, languageKey: { "test" })
        var aiRequests = 0
        var ready = 0
        controller.onTranscriptReady = { _ in aiRequests += 1 }
        controller.onReady = { _ in ready += 1 }
        controller.process(record.id)
        await controller.waitUntilIdle()
        XCTAssertEqual(aiRequests, 0, "a very short meeting doesn't go to the AI agent until confirmed either")
        // A few words aren't summarized until the user confirms; it may have been started by mistake.
        let transcribed = try XCTUnwrap(store.record(record.id))
        XCTAssertEqual(transcribed.status, .ready)
        XCTAssertEqual(transcribed.segments.count, 2)
        XCTAssertEqual(MeetingURLProtocol.uploads, 1)
        XCTAssertNil(transcribed.summary)
        XCTAssertEqual(transcribed.summaryNeedsConfirmation, true)
        XCTAssertEqual(controller.shortMeeting, record.id)

        controller.summarizeShortMeeting(record.id)
        await controller.waitUntilIdle()
        let result = try XCTUnwrap(store.record(record.id))
        XCTAssertNil(controller.shortMeeting)
        XCTAssertEqual(aiRequests, 1)
        XCTAssertEqual(ready, 2, "each finished pass can name a meeting still called by its date")
        XCTAssertNil(result.summaryNeedsConfirmation)
        XCTAssertTrue(result.markdown.contains("Ship Friday [00:00]"))
        XCTAssertEqual(MeetingStore(root: root).record(record.id)?.status, .ready)
    }

    // MARK: Edits during and after capture

    private func mockedSettings() -> AppSettings {
        var settings = AppSettings()
        settings.speechProvider = .openAI
        settings.speechBaseURL = "https://meeting.test/v1"
        settings.languageModelProvider = .openAI
        settings.languageModelBaseURL = "https://meeting.test/v1"
        return settings
    }

    private func useMockNetwork() {
        MeetingURLProtocol.reset()
        URLProtocol.registerClass(MeetingURLProtocol.self)
        addTeardownBlock { URLProtocol.unregisterClass(MeetingURLProtocol.self); MeetingURLProtocol.reset() }
    }

    func testEditsDuringProcessingSurviveAndRemovedTextNeverReturns() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let record = MeetingRecord(title: "Planning", settings: mockedSettings())
        try store.save(record)
        _ = try addAudio(store: store, record: record)
        useMockNetwork()
        let controller = MeetingController(store: store, speechKey: { "test" }, languageKey: { "test" })
        var edits = 0
        controller.onTranscriptEdited = { _ in edits += 1 }
        MeetingURLProtocol.onRequest = { path, _ in
            // While the second section uploads: the person keeps typing and clears the first section.
            guard path.contains("transcriptions"), MeetingURLProtocol.uploads == 2,
                  let first = store.record(record.id)?.segments.first else { return }
            store.edit(record.id, \.userNotes, text: "Last keystroke")
            store.edit(record.id, \.editedSummary, text: "My summary")
            try? controller.reviseTranscript(record.id, originals: [first], replacements: [first.id: ""])
        }
        controller.process(record.id, summarizeResult: false)
        await controller.waitUntilIdle()
        var saved = try XCTUnwrap(MeetingStore(root: root).record(record.id), "on disk, not just in memory")
        XCTAssertEqual(saved.status, .ready)
        XCTAssertEqual(saved.userNotes, "Last keystroke")
        XCTAssertEqual(saved.editedSummary, "My summary")
        XCTAssertEqual(saved.segments.map(\.text), ["", "Confirmed."])
        XCTAssertEqual(saved.segments.first?.edited, true)
        XCTAssertEqual(edits, 1)

        // Retrying never transcribes a removed section again.
        MeetingURLProtocol.onRequest = nil
        controller.process(record.id, summarizeResult: false)
        await controller.waitUntilIdle()
        XCTAssertEqual(MeetingURLProtocol.uploads, 2)
        XCTAssertEqual(store.record(record.id)?.segments.map(\.text), ["", "Confirmed."])

        // With every section removed, processing finishes without inventing a "no audio" failure.
        let second = try XCTUnwrap(store.record(record.id)?.segments.last)
        try controller.reviseTranscript(record.id, originals: [second], replacements: [second.id: "  "])
        controller.process(record.id)
        await controller.waitUntilIdle()
        saved = try XCTUnwrap(MeetingStore(root: root).record(record.id))
        XCTAssertEqual(saved.status, .ready)
        XCTAssertTrue(saved.clearedTranscript)
        XCTAssertEqual(MeetingURLProtocol.uploads, 2)
        XCTAssertEqual(MeetingURLProtocol.chatBodies.count, 0, "Nothing left to summarize")
        XCTAssertEqual(saved.userNotes, "Last keystroke")
    }

    func testSummaryRestartsOnEditAndUsesTheLatestNotes() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var record = MeetingRecord(title: "Planning", settings: mockedSettings())
        record.segments = [
            MeetingSegment(id: "p/microphone/chunk-00000.wav", track: "microphone", start: 0, duration: 15, text: "The secret plan is to rename the product."),
            MeetingSegment(id: "p/system/chunk-00000.wav", track: "system", start: 15, duration: 15, text: "We agreed the budget review moves to Thursday.")
        ]
        try store.save(record)
        store.edit(record.id, \.userNotes, text: "Early note")
        useMockNetwork()
        MeetingURLProtocol.summary = MeetingSummary(overview: [.init(text: "Budget review moved to Thursday.", sources: ["p/system/chunk-00000.wav"])],
                                                    decisions: [], actions: [])
        let controller = MeetingController(store: store, speechKey: { "test" }, languageKey: { "test" })
        MeetingURLProtocol.onRequest = { path, _ in
            guard !path.contains("transcriptions"), MeetingURLProtocol.chatBodies.count == 1,
                  let secret = store.record(record.id)?.segments.first else { return }
            try? controller.reviseTranscript(record.id, originals: [secret], replacements: [secret.id: ""])
            store.edit(record.id, \.userNotes, text: "Budget timing matters most")
        }
        controller.process(record.id, summarizeOnly: true)
        await controller.waitUntilIdle()

        let bodies = MeetingURLProtocol.chatBodies
        XCTAssertEqual(bodies.count, 2, "The edit restarts the summary on the edited transcript")
        XCTAssertTrue(bodies[0].contains("Early note"))
        XCTAssertFalse(bodies[1].contains("secret plan"), "Removed text never reaches the summary")
        XCTAssertTrue(bodies[1].contains("ATTENDEE NOTES"))
        XCTAssertTrue(bodies[1].contains("Budget timing matters most"), "Notes typed during processing steer the summary")
        let saved = try XCTUnwrap(MeetingStore(root: root).record(record.id))
        XCTAssertEqual(saved.status, .ready)
        XCTAssertEqual(saved.summary?.overview.map(\.text), ["Budget review moved to Thursday."])
        XCTAssertEqual(saved.userNotes, "Budget timing matters most")
        XCTAssertFalse(saved.markdown.contains("secret plan"))
    }

    func testEditWinsOverEchoCleanupButNotOverAnotherEdit() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var record = MeetingRecord(title: "Live", settings: AppSettings())
        let shown = MeetingSegment(id: "m/microphone/chunk-00000.wav", track: "microphone", start: 0, duration: 15, text: "what they said and my reply")
        record.segments = [shown]
        record.segments[0].text = "and my reply"
        record.segments[0].rawText = shown.text
        try store.save(record)
        let controller = MeetingController(store: store)
        // Echo cleanup rewrote the section while the editor was open: the person's text still wins.
        try controller.reviseTranscript(record.id, originals: [shown], replacements: [shown.id: "My reply"])
        XCTAssertEqual(store.record(record.id)?.segments.first?.text, "My reply")
        XCTAssertNil(store.record(record.id)?.segments.first?.rawText)
        // A second editor opened on the old text must not silently overwrite the first edit.
        XCTAssertThrowsError(try controller.reviseTranscript(record.id, originals: [shown], replacements: [shown.id: "Other"]))
        XCTAssertEqual(store.record(record.id)?.segments.first?.text, "My reply")
    }

    func testEchoCleanupNeverRestoresTextRemovedFromTheOtherSide() {
        let update = "So the quarterly numbers look good overall, revenue is up eight percent, and we should ship the release on Friday if QA signs off. Marketing has the launch post ready and support has updated the help center articles for the new billing page. The mobile team still needs two days for the offline mode, so that part goes out the following week with its own announcement."
        let system = MeetingSegment(id: "system/0", track: "system", start: 0, duration: 15, text: update)
        let mic = MeetingSegment(id: "microphone/1", track: "microphone", start: 1, duration: 15, text: update.lowercased() + " Sounds great, I'll prepare the notes tonight.")
        var segments = MeetingEcho.clean([system, mic])
        XCTAssertEqual(segments[1].text, "Sounds great, I'll prepare the notes tonight.")
        // The person removes the other side's section; then another section arrives nearby.
        segments[0].text = ""
        segments[0].edited = true
        let later = MeetingSegment(id: "microphone/2", track: "microphone", start: 17, duration: 5, text: "Okay.")
        segments.append(later)
        let recleaned = MeetingEcho.clean(segments, around: later)
        XCTAssertEqual(recleaned[1].text, "Sounds great, I'll prepare the notes tonight.")
        XCTAssertFalse(recleaned.map(\.text).joined().lowercased().contains("quarterly numbers"))
        XCTAssertEqual(recleaned[2].text, "Okay.")
    }
}

private final class MeetingURLProtocol: URLProtocol {
    static var summary = MeetingSummary(overview: [], decisions: [], actions: [])
    static var uploads = 0
    static var failuresRemaining = 0
    /// Request bodies sent to the language model, in order.
    static var chatBodies: [String] = []
    /// Runs on the main actor before the response is sent: simulates the person acting mid-request.
    static var onRequest: (@MainActor (String, String) -> Void)?
    static func reset() { summary = MeetingSummary(overview: [], decisions: [], actions: []); uploads = 0; failuresRemaining = 0; chatBodies = []; onRequest = nil }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "meeting.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private func bodyText() -> String {
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return String(decoding: data, as: UTF8.self)
    }
    override func startLoading() {
        let body: Data
        var status = 200
        let path = request.url?.path ?? ""
        if path.contains("transcriptions") {
            Self.uploads += 1
            if Self.failuresRemaining > 0 { Self.failuresRemaining -= 1; status = 503 }
            body = Data("{\"text\":\"Confirmed.\"}".utf8)
        } else {
            Self.chatBodies.append(bodyText())
            let content = String(data: try! JSONEncoder().encode(Self.summary), encoding: .utf8)!
            body = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
        }
        if let hook = Self.onRequest {
            let text = Self.chatBodies.last ?? ""
            if Thread.isMainThread { MainActor.assumeIsolated { hook(path, text) } }
            else { DispatchQueue.main.sync { MainActor.assumeIsolated { hook(path, text) } } }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
