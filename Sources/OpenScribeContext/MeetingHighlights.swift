import Foundation

/// The structured parts of a meeting's summary (overview, topics, decisions, action items, open and
/// deferred questions) for the local MCP tools.
///
/// Read from the Claude Code summary (`Meetings/<id>/ai/insights.json`) when there is one, with action
/// item status (done, dropped) and ticket links from `MeetingMemory/memory.json`; otherwise from the
/// language-model summary in `meeting.json`. Local only: this is not part of `ContextDocument`, so
/// cloud sync and the remote server see exactly what they did before.
///
/// Deliberately left out: attendee emails, speaker identification evidence, voice data, follow-up
/// email drafts and the redaction map.
public struct MeetingHighlights: Equatable, Sendable {
    public enum Source: String, Sendable {
        /// The agent summary (Claude Code or another ACP agent).
        case agent
        /// The built-in language-model summary.
        case summary
    }

    public struct Topic: Equatable, Sendable {
        public var title: String
        public var summary: String
        public var start: Double?
        public var end: Double?
    }

    public struct Decision: Equatable, Sendable {
        public var id: String
        public var text: String
        public var at: Double?
        public var topic: String?
    }

    public struct ActionItem: Equatable, Sendable {
        public var id: String
        public var text: String
        public var owner: String?
        /// yyyy-MM-dd when a deadline was resolved.
        public var due: String?
        /// The deadline as said ("next Friday").
        public var dueText: String?
        public var at: Double?
        /// "open", "resolved" or "dropped". Open unless the user ticked it off or a later meeting resolved it.
        public var status: String
        public var ticket: String?
        public var topic: String?
    }

    public struct OpenItem: Equatable, Sendable {
        public var id: String
        public var text: String
        public var raisedBy: String?
        public var at: Double?
    }

    public var source: Source
    public var overview: String?
    public var topics: [Topic] = []
    public var decisions: [Decision] = []
    public var actionItems: [ActionItem] = []
    public var openQuestions: [OpenItem] = []
    public var deferred: [OpenItem] = []
    public var generatedBy: String?
    public var generatedAt: Date?

    public var isEmpty: Bool {
        (overview ?? "").isEmpty && topics.isEmpty && decisions.isEmpty && actionItems.isEmpty && openQuestions.isEmpty && deferred.isEmpty
    }
}

// MARK: - Loading

/// Lenient mirror of `MeetingInsights` (OpenScribeInsights), keeping only what the tools expose.
struct StoredInsights: Decodable {
    struct Topic: Decodable { var id: String?; var title: String?; var summary: String?; var start: Double?; var end: Double? }
    struct Decision: Decodable { var id: String?; var text: String?; var condition: String?; var at: Double?; var topicId: String? }
    struct Action: Decodable {
        var id: String?; var text: String?; var owner: String?; var due: String?; var dueText: String?; var at: Double?; var topicId: String?
    }
    struct Open: Decodable { var id: String?; var text: String?; var raisedBy: String?; var at: Double? }

    var overview: String?
    var topics: [Topic]
    var decisions: [Decision]
    var actionItems: [Action]
    var openQuestions: [Open]
    var parkingLot: [Open]
    var generatedBy: String?
    var generatedAt: Date?

    private enum CodingKeys: String, CodingKey { case overview, topics, decisions, actionItems, openQuestions, parkingLot, generatedBy, generatedAt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        overview = (try? c.decodeIfPresent(String.self, forKey: .overview)) ?? nil
        topics = ((try? c.decodeIfPresent(LossyArray<Topic>.self, forKey: .topics)) ?? nil)?.elements ?? []
        decisions = ((try? c.decodeIfPresent(LossyArray<Decision>.self, forKey: .decisions)) ?? nil)?.elements ?? []
        actionItems = ((try? c.decodeIfPresent(LossyArray<Action>.self, forKey: .actionItems)) ?? nil)?.elements ?? []
        openQuestions = ((try? c.decodeIfPresent(LossyArray<Open>.self, forKey: .openQuestions)) ?? nil)?.elements ?? []
        parkingLot = ((try? c.decodeIfPresent(LossyArray<Open>.self, forKey: .parkingLot)) ?? nil)?.elements ?? []
        generatedBy = (try? c.decodeIfPresent(String.self, forKey: .generatedBy)) ?? nil
        generatedAt = ((try? c.decodeIfPresent(StoredDate.self, forKey: .generatedAt)) ?? nil)?.date
    }
}

/// Lenient mirror of `MeetingMemory` (OpenScribeInsights): only each item's status and ticket.
struct StoredMemoryStatuses: Decodable {
    struct Item: Decodable {
        struct Ticket: Decodable { var key: String?; var url: String? }
        var ref: String?
        var status: String?
        var ticket: Ticket?
    }
    var items: [Item]

    private enum CodingKeys: String, CodingKey { case items }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = ((try? c.decodeIfPresent(LossyArray<Item>.self, forKey: .items)) ?? nil)?.elements ?? []
    }

    /// "<meetingID>/<itemID>" → (status, ticket).
    var byRef: [String: (status: String, ticket: String?)] {
        var result: [String: (status: String, ticket: String?)] = [:]
        for item in items {
            guard let ref = item.ref else { continue }
            let ticket = item.ticket.flatMap { t in [t.key, t.url].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }
            result[ref.uppercased()] = (item.status ?? "open", ticket?.isEmpty == false ? ticket : nil)
        }
        return result
    }

    static func load(_ url: URL) -> StoredMemoryStatuses? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(StoredMemoryStatuses.self, from: data)
    }
}

extension MeetingHighlights {
    static func clean(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// From an agent summary. `statuses` is keyed by uppercased "<meetingID>/<itemID>".
    static func from(_ insights: StoredInsights, meetingID: String, statuses: [String: (status: String, ticket: String?)]) -> MeetingHighlights {
        var topicTitles: [String: String] = [:]
        for topic in insights.topics { if let id = topic.id, let title = clean(topic.title) { topicTitles[id] = title } }
        var highlights = MeetingHighlights(source: .agent, overview: clean(insights.overview))
        highlights.topics = insights.topics.compactMap { topic in
            guard let title = clean(topic.title) else { return nil }
            return Topic(title: title, summary: clean(topic.summary) ?? "", start: topic.start, end: topic.end)
        }
        highlights.decisions = insights.decisions.enumerated().compactMap { index, decision in
            guard var text = clean(decision.text) else { return nil }
            if let condition = clean(decision.condition), !text.localizedCaseInsensitiveContains(condition) { text += " (condition: \(condition))" }
            return Decision(id: decision.id ?? "d\(index + 1)", text: text, at: decision.at, topic: decision.topicId.flatMap { topicTitles[$0] })
        }
        highlights.actionItems = insights.actionItems.enumerated().compactMap { index, item in
            guard let text = clean(item.text) else { return nil }
            let id = item.id ?? "a\(index + 1)"
            let memory = statuses["\(meetingID)/\(id)".uppercased()]
            return ActionItem(id: id, text: text, owner: clean(item.owner), due: clean(item.due), dueText: clean(item.dueText), at: item.at,
                              status: memory?.status ?? "open", ticket: memory?.ticket, topic: item.topicId.flatMap { topicTitles[$0] })
        }
        func open(_ items: [StoredInsights.Open], prefix: String) -> [OpenItem] {
            items.enumerated().compactMap { index, item in
                guard let text = clean(item.text) else { return nil }
                let id = item.id ?? "\(prefix)\(index + 1)"
                return OpenItem(id: id, text: text, raisedBy: clean(item.raisedBy), at: item.at)
            }
        }
        highlights.openQuestions = open(insights.openQuestions, prefix: "q")
        highlights.deferred = open(insights.parkingLot, prefix: "p")
        highlights.generatedBy = clean(insights.generatedBy)
        highlights.generatedAt = insights.generatedAt
        return highlights
    }

    /// From the language-model summary in meeting.json. Times come from the first cited segment.
    static func from(_ summary: StoredSummary, segments: [StoredSegment]) -> MeetingHighlights? {
        let starts = Dictionary(segments.map { ($0.id, $0.start) }, uniquingKeysWith: { first, _ in first })
        func at(_ point: StoredSummaryPoint) -> Double? { point.sources.lazy.compactMap { starts[$0] }.first }
        let overview = summary.overview.compactMap { clean($0.text) }.joined(separator: " ")
        var highlights = MeetingHighlights(source: .summary, overview: overview.isEmpty ? nil : overview)
        highlights.decisions = summary.decisions.enumerated().compactMap { index, point in
            clean(point.text).map { Decision(id: "d\(index + 1)", text: $0, at: at(point), topic: nil) }
        }
        highlights.actionItems = summary.actions.enumerated().compactMap { index, point in
            clean(point.text).map { ActionItem(id: "a\(index + 1)", text: $0, owner: nil, due: nil, dueText: nil, at: at(point), status: "open", ticket: nil, topic: nil) }
        }
        return highlights.isEmpty ? nil : highlights
    }
}
