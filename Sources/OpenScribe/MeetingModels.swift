import Foundation
import OpenScribeInsights

struct AudioChunkDescriptor: Codable, Equatable {
    var filename: String
    var start: TimeInterval
    var duration: TimeInterval
}

enum MeetingStatus: String, Codable, CaseIterable {
    case recording, paused, saved, transcribing, summarizing, ready, interrupted, failed
    var title: String { rawValue.capitalized }
}

struct MeetingSegment: Codable, Identifiable, Equatable {
    var id: String // Relative audio path; stable across retries.
    var track: String
    var start: TimeInterval
    var duration: TimeInterval
    var text: String
    /// The microphone's text before the other side's echo was removed (see `MeetingEcho`); nil when
    /// nothing was removed.
    var rawText: String? = nil
    /// An empty edited segment is a tombstone. Its audio must never be transcribed again.
    var edited: Bool? = nil
    /// When each word of `rawText ?? text` was said, in seconds from `start`. Nil when the speech service gave no times.
    var wordStarts: [Double]? = nil
    /// Who said each part when the section was edited, so a correction never moves words to another voice.
    var savedParts: [SpokenWords.Saved]? = nil
    /// Audio of parts the user removed from a section that still has text, in seconds from `start`. Shared audio leaves it out.
    var removedAudio: [ClosedRange<Double>]? = nil
    /// When each word of `text` was said, in seconds from `start`.
    var textStarts: [Double]? {
        guard let rawText, let wordStarts else { return wordStarts }
        return SpokenWords.starts(for: text, heard: SpokenWords.words(rawText), at: wordStarts, matching: 0)
    }
    var timestamp: String { Self.timestamp(start) }
    static func timestamp(_ seconds: TimeInterval) -> String {
        let seconds = max(0, Int(seconds))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

struct MeetingSummary: Codable, Equatable {
    struct Point: Codable, Equatable, Identifiable {
        var text: String
        var sources: [String]
        var id: String { text + sources.joined() }
    }
    var overview: [Point]
    var decisions: [Point]
    var actions: [Point]

    /// Reads a model's reply leniently. Models often wrap the JSON in prose or a code fence, write a
    /// point as a bare string, or cite a segment by file name or timestamp instead of its exact ID.
    /// Citations are resolved against the transcript; when the model cited anything, points it could
    /// not tie to the transcript are dropped as likely inventions. A reply with no citations at all
    /// (a model that ignored the format) keeps its points, shown without timestamps.
    static func parse(_ response: String, segments: [MeetingSegment]) throws -> MeetingSummary {
        guard let start = response.firstIndex(of: "{"), let end = response.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(response[start...end].utf8)) as? [String: Any] else {
            throw MeetingError.invalidSummary
        }
        let resolve = SourceResolver(segments: segments)
        func points(_ keys: [String]) -> [(text: String, cited: [String], claimed: Bool)] {
            let raw = keys.lazy.compactMap { object[$0] as? [Any] }.first ?? []
            return raw.compactMap { item in
                let text: String
                var claimed: [String] = []
                if let string = item as? String {
                    text = string
                } else if let dict = item as? [String: Any] {
                    text = (dict["text"] ?? dict["point"] ?? dict["summary"] ?? dict["action"] ?? dict["decision"]) as? String ?? ""
                    let sources = dict["sources"] ?? dict["source"] ?? dict["segment_ids"] ?? dict["ids"]
                    claimed = (sources as? [Any])?.compactMap { "\($0)" } ?? (sources.map { ["\($0)"] } ?? [])
                } else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return (trimmed, resolve(claimed), !claimed.isEmpty)
            }
        }
        let overview = points(["overview", "summary", "key_points", "topics"])
        let decisions = points(["decisions"])
        let actions = points(["actions", "action_items", "actionItems"])
        let all = overview + decisions + actions
        let anyCited = all.contains { !$0.cited.isEmpty }
        func keep(_ list: [(text: String, cited: [String], claimed: Bool)]) -> [Point] {
            list.filter { !anyCited || !$0.cited.isEmpty }.map { Point(text: $0.text, sources: $0.cited) }
        }
        return MeetingSummary(overview: keep(overview), decisions: keep(decisions), actions: keep(actions))
    }

    /// Maps what a model cited to real segment IDs: exact ID, file name, or a [mm:ss] timestamp.
    private struct SourceResolver {
        let ids: Set<String>
        let byName: [String: String]
        let byStamp: [String: String]

        init(segments: [MeetingSegment]) {
            ids = Set(segments.map(\.id))
            var names: [String: String] = [:], stamps: [String: String] = [:]
            for segment in segments {
                let name = (segment.id as NSString).lastPathComponent
                names[name] = names[name] == nil ? segment.id : "" // Ambiguous names resolve to nothing.
                if stamps[segment.timestamp] == nil { stamps[segment.timestamp] = segment.id }
            }
            byName = names.filter { !$0.value.isEmpty }
            byStamp = stamps
        }

        func callAsFunction(_ claimed: [String]) -> [String] {
            var result: [String] = []
            for raw in claimed {
                let value = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]()\"'")))
                let value2 = value.hasPrefix("ID: ") ? String(value.dropFirst(4)) : value
                let match = ids.contains(value2) ? value2
                    : byName[(value2 as NSString).lastPathComponent]
                    ?? value2.range(of: #"\d{1,3}:\d{2}"#, options: .regularExpression).flatMap { byStamp[Self.pad(String(value2[$0]))] }
                if let match, !result.contains(match) { result.append(match) }
            }
            return result
        }

        private static func pad(_ stamp: String) -> String { stamp.count == 4 ? "0" + stamp : stamp }
    }

}

struct MeetingRecord: Codable, Identifiable {
    var id = UUID()
    var title: String
    var createdAt = Date()
    var duration: TimeInterval = 0
    var status: MeetingStatus = .recording
    var summarizeOnStop = true
    var liveTranscription: Bool?
    var includesMicrophone = true
    var includesSystemAudio = true
    var settings: AppSettings
    var segments: [MeetingSegment] = []
    var summary: MeetingSummary?
    var recoveryNotice: String?
    var lastError: String?
    var microphoneLabel = "Microphone"
    var systemLabel = "System audio"
    /// What the user wrote during or after the meeting.
    var userNotes: String?
    /// A manual version always wins, including an intentionally blank document.
    var editedSummary: String?
    var agentSummary: String?
    var hasSpeech: Bool { segments.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
    var clearedTranscript: Bool { !hasSpeech && segments.contains { $0.edited == true } }

    var generatedSummary: String? {
        if let agentSummary { return agentSummary }
        guard let summary else { return nil }
        var blocks = summary.overview.map(\.text)
        for (heading, points) in [("Decisions", summary.decisions), ("Action items", summary.actions)] where !points.isEmpty {
            blocks.append("### \(heading)\n" + points.map { "- \($0.text)" }.joined(separator: "\n"))
        }
        return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
    }
    /// The transcript was too short to summarize automatically; waiting for the user to decide.
    var summaryNeedsConfirmation: Bool?
    /// The calendar event this recording belongs to, and who was invited (for attendance and briefs).
    var calendarEventID: String?
    var invitees: [Invitee]?
    /// Where the title came from, when its creator said so. A manual, calendar or imported title is never
    /// replaced by a suggestion. Nil on meetings started before this existed; see `effectiveTitleSource`.
    var titleSource: MeetingTitleSource?
    /// The latest title Claude Code suggested with its summary, kept even when it wasn't applied so it can be offered.
    var titleSuggestion: String?
    /// The suggestion OpenScribe put in place of a default title. While `title` still equals it, a later
    /// summary may refresh it; once the user renames the meeting, their title stays.
    var autoTitle: String?
    /// The `MeetingEcho.revision` whose rules last cleaned this transcript; nil for older meetings.
    var echoRevision: Int?

    var wordCount: Int { segments.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count } }

    var transcript: String {
        MeetingTranscript.passages(segments).map {
            "[\(MeetingSegment.timestamp($0.start))] \($0.track == "microphone" ? microphoneLabel : systemLabel)\n\($0.text)"
        }.joined(separator: "\n\n")
    }
    var markdown: String {
        var result = "# \(title)\n\n\(createdAt.formatted())\n\n"
        if let notes = userNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            result += "## My notes\n\n\(notes)\n\n"
        }
        if let document = editedSummary ?? agentSummary {
            if !document.isEmpty { result += "## Summary\n\n\(document)\n\n" }
        } else if let summary {
            for (heading, points) in [("Summary", summary.overview), ("Decisions", summary.decisions), ("Action items", summary.actions)] {
                result += "## \(heading)\n\n"
                result += points.isEmpty ? "None identified.\n\n" : points.map { point in
                    let stamps = point.sources.compactMap { id in segments.first { $0.id == id }?.timestamp }.joined(separator: ", ")
                    return stamps.isEmpty ? "- \(point.text)" : "- \(point.text) [\(stamps)]"
                }.joined(separator: "\n") + "\n\n"
            }
        }
        return result + "## Transcript\n\n" + transcript
    }
}


extension MeetingRecord {
    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, duration, status, summarizeOnStop, liveTranscription
        case includesMicrophone, includesSystemAudio, settings, segments, summary
        case recoveryNotice, lastError, microphoneLabel, systemLabel, userNotes, summaryNeedsConfirmation
        case calendarEventID, invitees, editedSummary, agentSummary
        case titleSource, titleSuggestion, autoTitle, echoRevision
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        settings = try values.decode(AppSettings.self, forKey: .settings)
        duration = try values.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0
        status = try values.decodeIfPresent(MeetingStatus.self, forKey: .status) ?? .saved
        summarizeOnStop = try values.decodeIfPresent(Bool.self, forKey: .summarizeOnStop) ?? true
        liveTranscription = try values.decodeIfPresent(Bool.self, forKey: .liveTranscription)
        includesMicrophone = try values.decodeIfPresent(Bool.self, forKey: .includesMicrophone) ?? true
        includesSystemAudio = try values.decodeIfPresent(Bool.self, forKey: .includesSystemAudio) ?? true
        segments = try values.decodeIfPresent([MeetingSegment].self, forKey: .segments) ?? []
        summary = try values.decodeIfPresent(MeetingSummary.self, forKey: .summary)
        recoveryNotice = try values.decodeIfPresent(String.self, forKey: .recoveryNotice)
        lastError = try values.decodeIfPresent(String.self, forKey: .lastError)
        microphoneLabel = try values.decodeIfPresent(String.self, forKey: .microphoneLabel) ?? "Microphone"
        systemLabel = try values.decodeIfPresent(String.self, forKey: .systemLabel) ?? "System audio"
        editedSummary = try values.decodeIfPresent(String.self, forKey: .editedSummary)
        agentSummary = try values.decodeIfPresent(String.self, forKey: .agentSummary)
        userNotes = try values.decodeIfPresent(String.self, forKey: .userNotes)
        summaryNeedsConfirmation = try values.decodeIfPresent(Bool.self, forKey: .summaryNeedsConfirmation)
        calendarEventID = try values.decodeIfPresent(String.self, forKey: .calendarEventID)
        invitees = try? values.decodeIfPresent([Invitee].self, forKey: .invitees)
        // An unknown source written by a newer version is treated as manual: never overwrite what we can't read.
        if values.contains(.titleSource) {
            titleSource = (try? values.decodeIfPresent(MeetingTitleSource.self, forKey: .titleSource)) ?? .manual
        }
        titleSuggestion = try? values.decodeIfPresent(String.self, forKey: .titleSuggestion)
        autoTitle = try? values.decodeIfPresent(String.self, forKey: .autoTitle)
        echoRevision = try? values.decodeIfPresent(Int.self, forKey: .echoRevision)
    }
}

/// Who chose a meeting's title. Only `.placeholder` and `.suggested` titles may be replaced automatically.
enum MeetingTitleSource: String, Codable, Equatable {
    /// "Meeting Dec 19, 2026 at 10:00 AM", or blank: nobody named it yet.
    case placeholder
    /// A Claude Code suggestion OpenScribe applied in place of a placeholder.
    case suggested
    /// Typed by the user, when starting or by renaming.
    case manual
    /// The calendar event's title.
    case calendar
    /// Carried over from an imported recording or file.
    case imported
}

extension MeetingRecord {
    /// The default title `MeetingController.start` gives a meeting started without a name.
    static func placeholderTitle(for date: Date) -> String { "Meeting \(date.formatted(date: .abbreviated, time: .shortened))" }

    /// Whether `title` is a default nobody chose: blank, a bare "Meeting"/"Untitled", or "Meeting <start time>".
    /// The start-time form is matched against the meeting's own start (± 2 minutes), so a title the user
    /// typed that merely contains a date isn't mistaken for a default.
    static func isPlaceholderTitle(_ title: String, createdAt: Date) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || ["meeting", "untitled", "untitled meeting", "new meeting"].contains(trimmed.lowercased()) { return true }
        guard trimmed.hasPrefix("Meeting ") else { return false }
        return stride(from: -120.0, through: 120.0, by: 60).contains { placeholderTitle(for: createdAt.addingTimeInterval($0)) == trimmed }
    }

    /// The recorded source, or the best inference for meetings saved before sources were recorded.
    var effectiveTitleSource: MeetingTitleSource {
        // A suggestion stays "suggested" only while the title is still exactly what OpenScribe put there.
        if let autoTitle, title == autoTitle, titleSource == nil || titleSource == .suggested || titleSource == .placeholder { return .suggested }
        if let titleSource, titleSource != .suggested { return titleSource == .placeholder && !Self.isPlaceholderTitle(title, createdAt: createdAt) ? .manual : titleSource }
        if calendarEventID != nil { return .calendar }
        return Self.isPlaceholderTitle(title, createdAt: createdAt) ? .placeholder : .manual
    }

    /// True when a suggestion may replace the title without asking.
    var acceptsAutomaticTitle: Bool { [.placeholder, .suggested].contains(effectiveTitleSource) }

    /// Records a suggestion and applies it when the title is still a default (or an earlier suggestion).
    /// Returns whether the title changed. Manual, calendar and imported titles are left alone; the
    /// suggestion is still kept in `titleSuggestion` for the UI to offer.
    @discardableResult
    mutating func receiveTitleSuggestion(_ raw: String?) -> Bool {
        guard let suggestion = MeetingTitleSuggestion.clean(raw) else { return false }
        titleSuggestion = suggestion
        guard acceptsAutomaticTitle, suggestion != title else { return false }
        title = suggestion
        autoTitle = suggestion
        titleSource = .suggested
        return true
    }

    /// The user asked for a new title. It replaces whatever is there and stays replaceable by later
    /// summaries until the user edits it.
    @discardableResult
    mutating func useGeneratedTitle(_ raw: String?) -> Bool {
        guard let suggestion = MeetingTitleSuggestion.clean(raw) else { return false }
        titleSuggestion = suggestion
        guard suggestion != title || titleSource != .suggested else { return false }
        title = suggestion
        autoTitle = suggestion
        titleSource = .suggested
        return true
    }

    /// The user chose the stored suggestion (e.g. a "Use suggested title" button). It then counts as theirs.
    @discardableResult
    mutating func acceptTitleSuggestion() -> Bool {
        guard let titleSuggestion, titleSuggestion != title else { return false }
        title = titleSuggestion
        titleSource = .manual
        autoTitle = nil
        return true
    }

    /// The suggestion worth offering: one that differs from the current title.
    var pendingTitleSuggestion: String? {
        guard let titleSuggestion, titleSuggestion != title else { return nil }
        return titleSuggestion
    }
}

enum MeetingError: LocalizedError {
    case noSource, noAudio, invalidSummary, unavailableDisplay
    var errorDescription: String? {
        switch self {
        case .noSource: return "Choose microphone, system audio, or both."
        case .noAudio: return "No readable audio was found. Check the selected sources and permissions."
        case .invalidSummary: return "The language model didn’t return a summary OpenScribe could read. Your transcript is safe; try again, or pick a different model in Settings → AI → API & Models."
        case .unavailableDisplay: return "System audio capture needs an available display and Screen & System Audio Recording access."
        }
    }
}


extension MeetingInsights {
    /// Keep the narrative readable without opening the timeline or a single topic card.
    var document: String {
        var blocks = [overview].compactMap { $0 }.filter { !$0.isEmpty }
        for topic in topics {
            let text = topic.summary.isEmpty ? topic.line ?? "" : topic.summary
            if !text.isEmpty { blocks.append("### \(topic.title)\n\(text)") }
        }
        let actions = actionItems.map { item in
            [item.text, item.owner, item.due.flatMap(DueDate.short) ?? item.due ?? item.dueText].compactMap { $0 }.joined(separator: " · ")
        }
        for (heading, lines) in [("Decisions", decisions.map(\.sentence)), ("Action items", actions),
                                 ("Blockers", (blockers ?? []).map(\.text)),
                                 ("Open questions", openQuestions.map(\.text)), ("Deferred", parkingLot.map(\.text))] where !lines.isEmpty {
            blocks.append("### \(heading)\n" + lines.map { "- \($0)" }.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }
}
