import AppKit
import AVFoundation
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import OpenScribeContext
import OpenScribeInsights

/// A share is an explicit snapshot. Never encode the record, raw text, removed passages or invitees.
/// Version 2 adds what the hosted page needs to look like the app: topics, talk time, action items,
/// decisions, speaker-labelled passages and, when chosen, an encrypted copy of the audio.
struct MeetingShare: Codable, Equatable {
    var version: Int? = 2
    let title: String
    let date: String
    let duration: String
    var durationSeconds: Double?
    let summary: String?
    let notes: String?
    /// Plain text for Markdown, email and older viewers.
    let transcript: String?
    var passages: [Passage]?
    var topics: [Topic]?
    var talkTime: [Talk]?
    var talkTimeEstimated: Bool?
    var actionItems: [Action]?
    var decisions: [Decision]?
    var openQuestions: [Open]?
    var parkingLot: [Open]?
    var keyQuote: Quote?
    /// Set when the link also carries the audio, encrypted with the same key.
    var audio: Audio?

    struct Passage: Codable, Equatable { var start: Double; var speaker: String; var text: String }
    struct Topic: Codable, Equatable { var title: String; var start: Double; var end: Double; var sentiment: String; var summary: String? }
    struct Talk: Codable, Equatable { var name: String; var seconds: Double; var share: Double; var you: Bool? }
    struct Action: Codable, Equatable { var text: String; var owner: String?; var due: String?; var at: Double?; var done: Bool? }
    struct Decision: Codable, Equatable { var text: String; var by: [String]?; var at: Double? }
    struct Open: Codable, Equatable { var text: String; var by: String?; var at: Double? }
    struct Quote: Codable, Equatable { var text: String; var speaker: String?; var at: Double? }
    struct Audio: Codable, Equatable { var type: String; var bytes: Int }

    struct Selection: Equatable {
        var summary = true
        var notes = false
        var transcript = true
        var audio = false
    }

    /// - Parameters:
    ///   - insights: the agent's structured summary, shared with the summary.
    ///   - voices: who spoke, for a transcript without a summary.
    ///   - turns: who spoke when, so passages name people instead of audio sources.
    ///   - completed: ids of action items ticked off in the app.
    init(_ record: MeetingRecord, insights: MeetingInsights? = nil, voices: MeetingInsights? = nil, turns: [SpeakerTurn] = [],
         completed: Set<String> = [], selection: Selection) {
        title = record.title
        date = record.createdAt.formatted(date: .long, time: .shortened)
        duration = FlowFormat.duration(record.duration)
        durationSeconds = record.duration > 0 ? record.duration : nil
        func trimmed(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        summary = selection.summary ? trimmed(record.editedSummary ?? record.agentSummary ?? record.generatedSummary) : nil
        notes = selection.notes ? trimmed(record.userNotes) : nil
        let people = MeetingPeople(record: record, insights: insights ?? voices)
        if selection.transcript, record.hasSpeech {
            let passages = Self.passages(record, turns: turns, label: { part in
                part.words.voices.isEmpty ? (part.segment.track == "microphone" ? record.microphoneLabel : record.systemLabel)
                    : part.words.voices.map(people.name).joined(separator: ", ")
            })
            self.passages = passages
            transcript = passages.map { "[\(MeetingSegment.timestamp($0.start))] \($0.speaker)\n\($0.text)" }.joined(separator: "\n\n")
        } else {
            transcript = nil
        }
        guard selection.summary, summary != nil, let insights else { return }
        topics = insights.topics.map { .init(title: $0.title, start: $0.start, end: $0.end, sentiment: $0.sentiment.rawValue,
                                             summary: trimmed($0.summary)) }
        let participation = MeetingParticipation(record: record, insights: insights)
        talkTime = participation.rows.map { .init(name: participation.label($0), seconds: $0.seconds, share: $0.share,
                                                  you: $0.speakerId == participation.userID ? true : nil) }
        talkTimeEstimated = participation.estimated
        actionItems = insights.actionItems.map {
            .init(text: $0.text, owner: $0.owner.map(people.name), due: $0.due.flatMap(DueDate.short) ?? $0.dueText,
                  at: $0.at, done: completed.contains($0.id) ? true : nil)
        }
        decisions = insights.decisions.map { .init(text: $0.sentence, by: $0.madeBy.isEmpty ? nil : people.names($0.madeBy), at: $0.at) }
        openQuestions = insights.openQuestions.map { .init(text: $0.text, by: $0.raisedBy.map(people.name), at: $0.at) }
        parkingLot = insights.parkingLot.map { .init(text: $0.text, by: $0.raisedBy.map(people.name), at: $0.at) }
        keyQuote = insights.keyQuote.map { .init(text: $0.text, speaker: $0.speaker.map(people.name), at: $0.at) }
    }

    /// Consecutive speech by the same person, as in the app's transcript. Removed passages are skipped.
    static func passages(_ record: MeetingRecord, turns: [SpeakerTurn], label: (MeetingTranscriptPart) -> String) -> [Passage] {
        let parts: [MeetingTranscriptPart] = record.segments.flatMap { MeetingTranscript.parts($0, turns: turns) }
        let spoken = parts.sorted { $0.words.start == $1.words.start ? $0.id < $1.id : $0.words.start < $1.words.start }
        var result: [Passage] = []
        var lastEnd: Double = -.infinity
        for part in spoken {
            let speaker = label(part), start = part.words.start
            if var last = result.last, last.speaker == speaker, start - lastEnd <= 3, start - last.start < 90 {
                last.text += " " + part.words.text
                result[result.count - 1] = last
            } else {
                result.append(.init(start: start, speaker: speaker, text: part.words.text))
            }
            lastEnd = max(lastEnd, part.segment.start + part.segment.duration)
        }
        return result
    }

    var isEmpty: Bool { summary == nil && notes == nil && transcript == nil }

    var markdown: String {
        var sections = ["# \(title)", "\(date) · \(duration)"]
        if let summary { sections.append("## Summary\n\n" + summary) }
        if let notes { sections.append("## Notes\n\n" + notes) }
        if let transcript { sections.append("## Transcript\n\n" + transcript) }
        return sections.joined(separator: "\n\n")
    }

    /// Encrypts the snapshot. The same key also encrypts the audio, so one link fragment opens both.
    func seal(key: SymmetricKey = SymmetricKey(size: .bits256)) throws -> (body: Data, fragment: String) {
        let box = try AES.GCM.seal(JSONEncoder().encode(self), using: key)
        guard let body = box.combined?.base64EncodedData(), body.count <= 1_500_000 else {
            throw CloudSyncController.CloudError.server(413, "Too long for a link. Choose fewer sections or save a file.")
        }
        return (body, Self.fragment(for: key))
    }

    static func fragment(for key: SymmetricKey) -> String {
        key.withUnsafeBytes { Data($0).base64EncodedString() }
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

enum MeetingShareAudio {
    /// Both tracks mixed to mono AAC, like cloud recordings, from every saved audio section (transcribed
    /// or not). Passages the user removed from the transcript are silent on every track: without
    /// headphones the microphone heard the other side too, so a link never plays what was deleted.
    static func export(_ record: MeetingRecord, chunks: [MeetingSegment]? = nil, directory: URL) async throws -> URL {
        let base = directory.standardizedFileURL.resolvingSymlinksInPath()
        var seen = Set<String>()
        let removed = record.segments.filter { $0.edited == true && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let removedIDs = Set(removed.map(\.id))
        let parts = (chunks ?? record.segments).filter { !removedIDs.contains($0.id) }
            .compactMap { segment -> ContextAttachment.Part? in
                let url = base.appendingPathComponent(segment.id).standardizedFileURL
                guard seen.insert(segment.id).inserted, url.path.hasPrefix(base.path + "/"),
                      FileManager.default.fileExists(atPath: url.path) else { return nil }
                return .init(url: url, track: segment.track, start: segment.start)
            }
        guard !parts.isEmpty else { throw MeetingPlaybackError.noAudio }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("OpenScribe-share-\(UUID().uuidString).m4a")
        // The other track can hold a passage a little early or late: the microphone hears the speakers late
        // (see SpeakerBleed.lags), and a caller's speakers can send the person's own words back. Mute that much either side.
        let pad = Double(max(-SpeakerBleed.lags.lowerBound, SpeakerBleed.lags.upperBound)) / SpeakerBleed.framesPerSecond
        // One person's words can be removed from a section that still holds someone else's.
        let spans = removed.map { $0.start...$0.start + $0.duration }
            + record.segments.flatMap { segment in (segment.removedAudio ?? []).map { segment.start + $0.lowerBound...segment.start + $0.upperBound } }
        let silent = spans.map { CMTimeRange(start: CMTime(seconds: max(0, $0.lowerBound - pad), preferredTimescale: 48_000),
                                             end: CMTime(seconds: $0.upperBound + pad, preferredTimescale: 48_000)) }
        try await CloudMedia.mixdown(parts, silencing: silent, to: output)
        return output
    }
}

struct MeetingShareSheet: View {
    let record: MeetingRecord
    let controller: AppController
    @ObservedObject var cloud: CloudSyncController
    @Environment(\.dismiss) private var dismiss
    @State private var selection: MeetingShare.Selection
    @State private var link: URL?
    @State private var busy = false
    @State private var status: String?
    @State private var confirmRevoke = false
    private let insights: MeetingInsights?
    private let voices: MeetingInsights?
    private let turns: [SpeakerTurn]
    private let completed: Set<String>

    init(record: MeetingRecord, controller: AppController, cloud: CloudSyncController) {
        self.record = record
        self.controller = controller
        self.cloud = cloud
        let intelligence = controller.intelligence
        insights = intelligence.insights(for: record.id)
        // Diarized voices, so a shared transcript names people rather than audio sources.
        let spoken = intelligence.transcript(for: record.id)
        turns = spoken?.turns ?? []
        voices = intelligence.voices(for: record.id, in: spoken)
        let prefix = record.id.uuidString + "/"
        completed = Set(intelligence.memoryStore.load().items.filter { $0.ref.hasPrefix(prefix) && $0.status == .resolved }
            .map { String($0.ref.dropFirst(prefix.count)) })
        let hasSummary = !((record.editedSummary ?? record.agentSummary ?? record.generatedSummary) ?? "").isEmpty
        _selection = State(initialValue: .init(summary: hasSummary, transcript: record.hasSpeech))
    }

    private func snapshot(_ selection: MeetingShare.Selection) -> MeetingShare {
        MeetingShare(record, insights: insights, voices: voices, turns: turns, completed: completed, selection: selection)
    }

    private var hasAudio: Bool { record.status != .recording && (!record.segments.isEmpty || controller.meetings.store.hasAudio(record.id)) }

    var body: some View {
        let share = snapshot(selection)
        VStack(alignment: .leading, spacing: 16) {
            Text("Share meeting").font(.title2.bold())
            Text(record.title).lineLimit(2).foregroundStyle(.secondary)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(insights == nil ? "Summary" : "Summary, timeline, talk time and action items", isOn: $selection.summary)
                        .disabled((record.editedSummary ?? record.agentSummary ?? record.generatedSummary ?? "").isEmpty)
                    Toggle("Transcript", isOn: $selection.transcript).disabled(!record.hasSpeech)
                    Toggle("Audio recording", isOn: $selection.audio).disabled(!hasAudio)
                    Toggle("My notes", isOn: $selection.notes).disabled((record.userNotes ?? "").isEmpty)
                    if selection.audio {
                        Text("Both sides of the call, mixed. Passages you removed from the transcript are silent.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
            if share.isEmpty && !selection.audio {
                Text("Select at least one section to share.").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Save Markdown…") {
                    NoteExporter.save(share.markdown, suggestedName: share.title,
                                      type: UTType(filenameExtension: "md") ?? .plainText, controller: controller)
                }.disabled(share.isEmpty)
                Button("Draft email…") { email(share.markdown) }.disabled(share.isEmpty)
                if selection.audio { Button("Save audio…") { saveAudio() } }
            }
            Divider()
            Text("Web link").font(.headline)
            Text("Anyone with the link can open the selected sections\(selection.audio ? " and audio" : "") for 7 days. It is encrypted on this Mac; the key is in the link. Creating a link replaces the previous one. Later edits and local deletion won’t change this copy.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if cloud.signedIn {
                HStack {
                    if let link {
                        Button("Copy link") { FlowFormat.copy(link.absoluteString); status = "Link copied" }
                        Link("Open", destination: link)
                        Button("Email link…") { email(link.absoluteString) }
                    } else {
                        Button("Create link") { publish() }.disabled(share.isEmpty && !selection.audio)
                    }
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Revoke link…", role: .destructive) { confirmRevoke = true }
                }
            } else if cloud.account == .signingIn {
                Button("Cancel sign-in") { cloud.cancelSignIn() }
            } else {
                Button("Sign in to OpenScribe Cloud…") { cloud.signIn() }
                if let error = cloud.error { Text(error).font(.callout) }
            }
            if let status { Text(status).font(.callout).textSelection(.enabled) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(24).frame(width: 470).disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: selection) { _, _ in link = nil; status = nil }
        .onChange(of: cloud.account) { _, _ in link = nil; status = nil }
        .confirmationDialog("Revoke the current link for this meeting?", isPresented: $confirmRevoke) {
            Button("Revoke link", role: .destructive) { revoke() }
        }
    }

    private func exportAudio() async throws -> URL {
        status = "Preparing audio…"
        let store = controller.meetings.store
        return try await MeetingShareAudio.export(record, chunks: try store.audioChunks(for: record.id), directory: store.directory(for: record.id))
    }

    private func publish() {
        busy = true
        status = nil
        let share = snapshot(selection)
        let withAudio = selection.audio
        Task { @MainActor in
            defer { busy = false }
            var audio: URL?
            defer { if let audio { try? FileManager.default.removeItem(at: audio) } }
            do {
                if withAudio { audio = try await exportAudio() }
                status = withAudio ? "Uploading…" : nil
                link = try await cloud.shareMeeting(record.id, snapshot: share, audio: audio)
                status = "Link ready. Copy it before closing."
            } catch { status = error.localizedDescription }
        }
    }

    private func saveAudio() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m4a") ?? .audio]
        panel.nameFieldStringValue = record.title.replacingOccurrences(of: "/", with: "-") + ".m4a"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let audio = try await exportAudio()
                defer { try? FileManager.default.removeItem(at: audio) }
                if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                try FileManager.default.moveItem(at: audio, to: destination)
                status = "Audio saved."
            } catch { status = error.localizedDescription }
        }
    }

    private func revoke() {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await cloud.revokeMeetingLink(record.id)
                link = nil
                status = "No active link for this meeting."
            } catch { status = error.localizedDescription }
        }
    }

    private func email(_ body: String) {
        guard let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [body]) else {
            status = "Set up an email app to draft a message, or save a file."
            return
        }
        service.subject = record.title
        service.perform(withItems: [body])
    }
}
