import Foundation
import OpenScribeContext

/// The structured summary an agent produces for one meeting. Times are seconds from the start of the
/// recording. Talk time is computed locally from diarized audio, never by the model.
///
/// Version 2 added groups, lines, points and blockers, and writes speakers as "{S2}" (see `SpeakerText`).
/// Version 1 files stay as they are, so everything added since is optional.
public struct MeetingInsights: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public struct Language: Codable, Equatable, Sendable {
        public var primary: String
        public var others: [String]
        public init(primary: String = "en", others: [String] = []) { self.primary = primary; self.others = others }
    }

    public struct Attendee: Codable, Equatable, Sendable, Identifiable {
        public enum Source: String, Codable, Sendable { case calendar, transcript, both, user }
        public var id: String { email ?? name }
        public var name: String
        public var email: String?
        public var source: Source
        public var attended: Bool
        public var speakerIds: [String]
        public init(name: String, email: String? = nil, source: Source, attended: Bool, speakerIds: [String] = []) {
            self.name = name; self.email = email; self.source = source; self.attended = attended; self.speakerIds = speakerIds
        }
    }

    /// The model's proposal for who a diarized voice is, with the evidence it used.
    public struct SpeakerName: Codable, Equatable, Sendable {
        public var speakerId: String
        public var name: String?
        public var confidence: Double
        public var evidence: String
        public init(speakerId: String, name: String?, confidence: Double, evidence: String) {
            self.speakerId = speakerId; self.name = name; self.confidence = confidence; self.evidence = evidence
        }
    }

    public struct Cue: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case tension, agreement, longSilence = "long_silence", highEnergy = "high_energy", lowEnergy = "low_energy", laughter, other }
        public var kind: Kind
        public var at: Double
        public var note: String
        public init(kind: Kind, at: Double, note: String) { self.kind = kind; self.at = at; self.note = note }
    }

    /// A project, or a subject the meeting came back to, that several topics belong to.
    public struct Group: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        /// Where it stands at the end of the meeting.
        public var update: String?
        public init(id: String, title: String, update: String? = nil) { self.id = id; self.title = title; self.update = update }
    }

    public struct Point: Codable, Equatable, Sendable {
        public var text: String
        public var at: Double?
        public init(text: String, at: Double? = nil) { self.text = text; self.at = at }
    }

    public struct Topic: Codable, Equatable, Sendable, Identifiable {
        public enum Sentiment: String, Codable, Sendable { case positive, neutral, tense, mixed, agreement }
        public enum Energy: String, Codable, Sendable { case low, medium, high }
        public var id: String
        public var title: String
        public var summary: String
        public var start: Double
        public var end: Double
        public var segmentIds: [String]
        public var sentiment: Sentiment
        public var energy: Energy
        public var cues: [Cue]
        /// Links this topic to a thread of the same subject in earlier meetings.
        public var recurringTopicId: String?
        public var groupId: String?
        public var shortTitle: String?
        /// The result of the topic in one sentence.
        public var line: String?
        public var points: [Point]?
        public var sideDiscussion: Bool?
        public init(id: String, title: String, summary: String, start: Double, end: Double, segmentIds: [String] = [],
                    sentiment: Sentiment = .neutral, energy: Energy = .medium, cues: [Cue] = [], recurringTopicId: String? = nil) {
            self.id = id; self.title = title; self.summary = summary; self.start = start; self.end = end; self.segmentIds = segmentIds
            self.sentiment = sentiment; self.energy = energy; self.cues = cues; self.recurringTopicId = recurringTopicId
        }
    }

    public struct Decision: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var text: String
        public var topicId: String?
        public var at: Double?
        public var madeBy: [String]
        public var segmentIds: [String]
        /// What has to be true first, when they agreed on one.
        public var condition: String?
        /// The decision with its condition, for places that show one line.
        public var sentence: String {
            guard let condition, !text.localizedCaseInsensitiveContains(condition) else { return text }
            return "\(text) (condition: \(condition))"
        }
        public init(id: String, text: String, topicId: String? = nil, at: Double? = nil, madeBy: [String] = [], segmentIds: [String] = []) {
            self.id = id; self.text = text; self.topicId = topicId; self.at = at; self.madeBy = madeBy; self.segmentIds = segmentIds
        }
    }

    public enum TicketPlatform: String, Codable, Sendable, CaseIterable { case linear, jira, plain }

    public struct ActionItem: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var text: String
        public var owner: String?
        public var ownerSpeakerId: String?
        /// ISO date (yyyy-MM-dd) when a deadline was stated and could be resolved.
        public var due: String?
        /// The deadline as said ("next Friday"), kept even when it couldn't be resolved.
        public var dueText: String?
        public var topicId: String?
        public var at: Double?
        public var segmentIds: [String]
        /// "<meetingID>/<itemID>" of the earlier item this repeats.
        public var carriedOverFrom: String?
        public var suggestedPlatform: TicketPlatform?
        public var suggestionReason: String?
        public init(id: String, text: String, owner: String? = nil, ownerSpeakerId: String? = nil, due: String? = nil, dueText: String? = nil,
                    topicId: String? = nil, at: Double? = nil, segmentIds: [String] = [], carriedOverFrom: String? = nil,
                    suggestedPlatform: TicketPlatform? = nil, suggestionReason: String? = nil) {
            self.id = id; self.text = text; self.owner = owner; self.ownerSpeakerId = ownerSpeakerId; self.due = due; self.dueText = dueText
            self.topicId = topicId; self.at = at; self.segmentIds = segmentIds; self.carriedOverFrom = carriedOverFrom
            self.suggestedPlatform = suggestedPlatform; self.suggestionReason = suggestionReason
        }
    }

    /// Blockers, open questions and parking-lot items: raised, but neither decided nor assigned.
    public struct OpenItem: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var text: String
        public var topicId: String?
        public var raisedBy: String?
        public var at: Double?
        public var segmentIds: [String]?
        public init(id: String, text: String, topicId: String? = nil, raisedBy: String? = nil, at: Double? = nil, segmentIds: [String]? = nil) {
            self.id = id; self.text = text; self.topicId = topicId; self.raisedBy = raisedBy; self.at = at; self.segmentIds = segmentIds
        }
    }

    /// A draft only. OpenScribe never sends email.
    public struct FollowUpEmail: Codable, Equatable, Sendable {
        public var topicId: String
        public var to: [String]
        public var subject: String
        public var body: String
        public init(topicId: String, to: [String], subject: String, body: String) { self.topicId = topicId; self.to = to; self.subject = subject; self.body = body }
    }

    public struct CarryOverResolution: Codable, Equatable, Sendable {
        public enum Status: String, Codable, Sendable { case resolved, stillOpen = "still_open", dropped }
        public var itemRef: String
        public var status: Status
        public var evidence: String
        public init(itemRef: String, status: Status, evidence: String) { self.itemRef = itemRef; self.status = status; self.evidence = evidence }
    }

    /// A short verbatim line that captures the meeting, shown under the overview.
    public struct KeyQuote: Codable, Equatable, Sendable {
        public var text: String
        public var speaker: String?
        public var at: Double?
        /// English rendering when the quote is in another language.
        public var translation: String?
        public init(text: String, speaker: String? = nil, at: Double? = nil, translation: String? = nil) {
            self.text = text; self.speaker = speaker; self.at = at; self.translation = translation
        }
    }

    public struct TalkTime: Codable, Equatable, Sendable {
        public var speakerId: String
        public var name: String?
        public var seconds: Double
        public var share: Double
        public init(speakerId: String, name: String?, seconds: Double, share: Double) { self.speakerId = speakerId; self.name = name; self.seconds = seconds; self.share = share }
    }

    public var schemaVersion = MeetingInsights.currentSchemaVersion
    public var language = Language()
    /// Two or three sentences: what was decided and who owns what. Optional so summaries saved before
    /// it existed still decode.
    public var overview: String?
    /// The words of the overview shown in bold.
    public var overviewHighlight: String?
    /// A short, specific title for the meeting ("Pricing for the Pro tier"), already cleaned by
    /// `MeetingTitleSuggestion`. The app applies it only to meetings that still have a default title.
    public var suggestedTitle: String?
    public var keyQuote: KeyQuote?
    public var attendees: [Attendee] = []
    public var speakers: [SpeakerName] = []
    /// "project" or "topic": what `groups` are.
    public var groupBy: String?
    public var groups: [Group]?
    public var topics: [Topic] = []
    public var blockers: [OpenItem]?
    public var decisions: [Decision] = []
    public var actionItems: [ActionItem] = []
    public var openQuestions: [OpenItem] = []
    public var parkingLot: [OpenItem] = []
    public var followUpEmails: [FollowUpEmail] = []
    public var carryOverResolutions: [CarryOverResolution] = []
    public var talkTime: [TalkTime] = []
    /// Older summaries did not distinguish audio tracks from individual voices.
    public var talkTimeIsEstimated: Bool?
    public var generatedBy: String = ""
    public var generatedAt: Date = Date()

    public init() {}
}

public enum InsightsParseError: Error, Equatable, LocalizedError {
    case noJSON
    case invalidJSON(String)
    case noTopics
    public var errorDescription: String? {
        switch self {
        case .noJSON: return "The reply contained no JSON object."
        case .invalidJSON(let problem): return "The reply was not valid JSON: \(problem)"
        case .noTopics: return "The reply contained no topics."
        }
    }
}

extension MeetingInsights {
    /// Reads an agent reply leniently (prose around the JSON, code fences, snake_case keys, numbers as
    /// strings, "mm:ss" timestamps) and validates it against the transcript: times are clamped to the
    /// recording, topics are ordered and made non-overlapping, and citations of unknown segments are dropped.
    public static func parse(_ reply: String, transcript: InsightsTranscript) throws -> MeetingInsights {
        let root = try extractJSONObject(reply)
        let validIDs = Set(transcript.entries.map(\.id))
        let duration = max(transcript.duration, transcript.entries.map(\.end).max() ?? 0)
        func list(_ keys: String...) -> [JSONValue] { keys.lazy.compactMap { root[$0]?.arrayValue }.first ?? [] }
        func str(_ value: JSONValue?, _ keys: String...) -> String? {
            for key in keys {
                if let text = value?[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
            }
            return nil
        }
        func time(_ value: JSONValue?, _ keys: String...) -> Double? {
            for key in keys { if let seconds = seconds(value?[key]) { return min(max(0, seconds), duration > 0 ? duration : seconds) } }
            return nil
        }
        func ids(_ value: JSONValue?, _ keys: String...) -> [String] {
            for key in keys {
                if let array = value?[key]?.arrayValue {
                    return array.compactMap { $0.stringValue ?? $0.intValue.map(String.init) }.filter { validIDs.isEmpty || validIDs.contains($0) }
                }
            }
            return []
        }
        func strings(_ value: JSONValue?, _ keys: String...) -> [String] {
            for key in keys {
                if let array = value?[key]?.arrayValue { return array.compactMap { $0.stringValue ?? $0["name"]?.stringValue } }
                if let single = value?[key]?.stringValue { return [single] }
            }
            return []
        }
        /// A speaker id, which some agents wrap in braces here as they do in text.
        func speaker(_ value: JSONValue?, _ keys: String...) -> String? {
            keys.lazy.compactMap { str(value, $0) }.first?.trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
        }

        var insights = MeetingInsights()
        if let language = root["language"] {
            insights.language = Language(primary: str(language, "primary") ?? language.stringValue ?? "en", others: strings(language, "others"))
        }
        insights.overview = str(root, "overview", "tldr", "summary")
        if let highlight = str(root, "overviewHighlight"), insights.overview?.contains(highlight) == true { insights.overviewHighlight = highlight }
        insights.suggestedTitle = MeetingTitleSuggestion.clean(str(root, "title", "suggestedTitle", "suggested_title", "meetingTitle", "meeting_title"))
        if let quote = root["keyQuote"] ?? root["key_quote"], let text = str(quote, "text", "quote") {
            insights.keyQuote = KeyQuote(text: text, speaker: str(quote, "speaker", "by"), at: time(quote, "at", "time"),
                                         translation: str(quote, "translation", "english"))
        }
        insights.speakers = list("speakers").compactMap { item in
            guard let id = speaker(item, "id", "speakerId", "speaker_id") else { return nil }
            return SpeakerName(speakerId: id, name: str(item, "name"), confidence: item["confidence"].flatMap(number) ?? 0.5,
                               evidence: str(item, "evidence") ?? "")
        }
        insights.attendees = list("attendees").compactMap { item in
            guard let name = str(item, "name") else { return nil }
            return Attendee(name: name, email: str(item, "email"), source: Attendee.Source(rawValue: str(item, "source") ?? "") ?? .transcript,
                            attended: item["attended"]?.boolValue ?? true, speakerIds: strings(item, "speakerIds", "speaker_ids"))
        }
        let groups = list("groups").compactMap { item -> Group? in
            guard let id = str(item, "id"), let title = str(item, "title", "name") else { return nil }
            return Group(id: id, title: title, update: str(item, "update"))
        }
        var topics: [Topic] = []
        for (index, item) in list("topics").enumerated() {
            guard let title = str(item, "title", "name") else { continue }
            let segmentIDs = ids(item, "segmentIds", "segment_ids", "sources")
            let cited = transcript.entries.filter { segmentIDs.contains($0.id) }
            guard var start = time(item, "start", "startSeconds", "start_seconds") ?? cited.map(\.start).min(),
                  var end = time(item, "end", "endSeconds", "end_seconds") ?? cited.map(\.end).max() else { continue }
            if end < start { swap(&start, &end) }
            let cues: [Cue] = (item["cues"]?.arrayValue ?? []).compactMap { cue in
                guard let at = time(cue, "at", "time") else { return nil }
                return Cue(kind: Cue.Kind(rawValue: str(cue, "kind", "type") ?? "") ?? .other, at: at, note: str(cue, "note", "text") ?? "")
            }
            var topic = Topic(id: str(item, "id") ?? "t\(index + 1)", title: title, summary: str(item, "summary", "text") ?? "",
                                start: start, end: end, segmentIds: segmentIDs,
                                sentiment: Topic.Sentiment(rawValue: str(item, "sentiment") ?? "") ?? .neutral,
                                energy: Topic.Energy(rawValue: str(item, "energy") ?? "") ?? .medium,
                                cues: cues, recurringTopicId: str(item, "recurringTopicId", "recurring_topic_id"))
            topic.groupId = str(item, "groupId").flatMap { id in groups.contains { $0.id == id } ? id : nil }
            topic.shortTitle = str(item, "shortTitle")
            topic.line = str(item, "line")
            topic.points = item["points"]?.arrayValue?.compactMap { point in
                (str(point, "text") ?? point.stringValue).map { Point(text: $0, at: time(point, "at", "time")) }
            }
            topic.sideDiscussion = item["sideDiscussion"]?.boolValue
            topics.append(topic)
        }
        insights.topics = normalizeTimeline(topics, duration: duration)
        guard !insights.topics.isEmpty else { throw InsightsParseError.noTopics }
        let used = groups.filter { group in insights.topics.contains { $0.groupId == group.id } }
        if !used.isEmpty { insights.groups = used; insights.groupBy = str(root, "groupBy") }
        let topicIDs = Set(insights.topics.map(\.id))
        func topicRef(_ item: JSONValue) -> String? { str(item, "topicId", "topic_id").flatMap { topicIDs.contains($0) ? $0 : nil } }

        insights.decisions = list("decisions").enumerated().compactMap { index, item in
            guard let text = str(item, "text", "decision") ?? item.stringValue else { return nil }
            var decision = Decision(id: str(item, "id") ?? "d\(index + 1)", text: text, topicId: topicRef(item), at: time(item, "at", "time"),
                                    madeBy: strings(item, "madeBy", "made_by"), segmentIds: ids(item, "segmentIds", "segment_ids", "sources"))
            decision.condition = str(item, "condition")
            return decision
        }
        insights.actionItems = list("actionItems", "action_items", "actions").enumerated().compactMap { index, item in
            guard let text = str(item, "text", "action", "title") ?? item.stringValue else { return nil }
            let owner = str(item, "owner") ?? str(item["owner"], "name")
            let ownerID = speaker(item, "ownerSpeakerId", "owner_speaker_id") ?? speaker(item["owner"], "speakerId", "speaker_id")
            return ActionItem(id: str(item, "id") ?? "a\(index + 1)", text: text,
                              owner: owner, ownerSpeakerId: ownerID,
                              due: str(item, "due", "dueDate", "due_date").flatMap(isoDate), dueText: str(item, "dueText", "due_text"),
                              topicId: topicRef(item), at: time(item, "at", "time"), segmentIds: ids(item, "segmentIds", "segment_ids", "sources"),
                              carriedOverFrom: str(item, "carriedOverFrom", "carried_over_from"),
                              suggestedPlatform: str(item, "suggestedPlatform", "suggested_platform").flatMap { TicketPlatform(rawValue: $0.lowercased()) },
                              suggestionReason: str(item, "suggestionReason", "suggestion_reason"))
        }
        func openItems(_ keys: [String], prefix: String) -> [OpenItem] {
            let raw = keys.lazy.compactMap { root[$0]?.arrayValue }.first ?? []
            return raw.enumerated().compactMap { index, item in
                guard let text = str(item, "text", "question") ?? item.stringValue else { return nil }
                return OpenItem(id: str(item, "id") ?? "\(prefix)\(index + 1)", text: text, topicId: topicRef(item),
                                raisedBy: str(item, "raisedBy", "raised_by"), at: time(item, "at", "time"),
                                segmentIds: ids(item, "segmentIds", "segment_ids", "sources"))
            }
        }
        insights.blockers = openItems(["blockers"], prefix: "b")
        insights.openQuestions = openItems(["openQuestions", "open_questions"], prefix: "q")
        insights.parkingLot = openItems(["parkingLot", "parking_lot"], prefix: "p")
        insights.followUpEmails = list("followUpEmails", "follow_up_emails").compactMap { item in
            guard let topic = topicRef(item), let subject = str(item, "subject"), let body = str(item, "body") else { return nil }
            return FollowUpEmail(topicId: topic, to: strings(item, "to"), subject: subject, body: body)
        }
        insights.carryOverResolutions = list("carryOverResolutions", "carry_over_resolutions").compactMap { item in
            guard let ref = str(item, "itemRef", "item_ref"), let status = CarryOverResolution.Status(rawValue: str(item, "status") ?? "") else { return nil }
            return CarryOverResolution(itemRef: ref, status: status, evidence: str(item, "evidence") ?? "")
        }
        return insights
    }

    /// Orders topics, clamps them to the recording and removes overlaps so the timeline is a flat band.
    static func normalizeTimeline(_ topics: [Topic], duration: Double) -> [Topic] {
        var sorted = topics.filter { $0.end > $0.start || duration == 0 }.sorted { $0.start < $1.start }
        for index in sorted.indices {
            if duration > 0 { sorted[index].end = min(sorted[index].end, duration) }
            if index > 0, sorted[index].start < sorted[index - 1].end { sorted[index].start = sorted[index - 1].end }
        }
        var seen = Set<String>()
        return sorted.filter { $0.end > $0.start }.map { topic in
            var topic = topic
            if !seen.insert(topic.id).inserted { topic.id += "-\(Int(topic.start))"; seen.insert(topic.id) }
            return topic
        }
    }

    static func extractJSONObject(_ text: String) throws -> JSONValue {
        var candidates: [Substring] = []
        // Prefer a fenced block; fall back to the outermost braces.
        if let fence = text.range(of: "```json") ?? text.range(of: "```"), let close = text.range(of: "```", range: fence.upperBound..<text.endIndex) {
            candidates.append(text[fence.upperBound..<close.lowerBound])
        }
        if let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close { candidates.append(text[open...close]) }
        var problem = InsightsParseError.noJSON
        for candidate in candidates {
            do {
                let value = try JSONDecoder().decode(JSONValue.self, from: Data(candidate.utf8))
                if value.objectValue != nil { return value }
            } catch DecodingError.dataCorrupted(let context) {
                // Foundation says what is wrong and where ("… around line 12, column 4"), which the agent can act on.
                let detail = (context.underlyingError as NSError?)?.userInfo["NSDebugDescription"] as? String
                problem = .invalidJSON(detail ?? context.debugDescription)
            }
        }
        throw problem
    }

    /// The summary as people read it: "{S2}" is the accepted name, or "Speaker 2" until there is one.
    /// The saved file keeps the ids, so a name can still change.
    public var readable: MeetingInsights { mappingJSON(SpeakerText.resolve) }

    func mappingJSON(_ transform: (JSONValue) -> JSONValue) -> MeetingInsights {
        guard let value = try? JSONValue.encoding(self), let data = try? JSONEncoder().encode(transform(value)),
              let mapped = try? JSONDecoder().decode(MeetingInsights.self, from: data) else { return self }
        return mapped
    }

    /// Names the agent suggested for voices nobody has named yet. Shown as guesses, never as facts.
    public var guesses: [SpeakerName] {
        // Estimated rows stand for entire audio sources, which may contain several people.
        guard schemaVersion >= 2, talkTimeIsEstimated != true else { return [] }
        return speakers.filter { guess in guess.name != nil && talkTime.contains { $0.speakerId == guess.speakerId && $0.name == nil } }
    }

    static func number(_ value: JSONValue) -> Double? {
        switch value {
        case .double(let number): return number
        case .int(let number): return Double(number)
        case .string(let text): return Double(text.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// Seconds from a number, a numeric string, or "mm:ss" / "hh:mm:ss".
    static func seconds(_ value: JSONValue?) -> Double? {
        guard let value else { return nil }
        if let number = number(value) { return number }
        guard let text = value.stringValue?.trimmingCharacters(in: CharacterSet(charactersIn: " []")) else { return nil }
        let parts = text.split(separator: ":").map { Double($0) }
        guard parts.count >= 2, parts.count <= 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }

    static func isoDate(_ text: String) -> String? {
        let trimmed = String(text.prefix(10))
        guard trimmed.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
        return trimmed
    }
}
