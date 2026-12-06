import Foundation

/// What OpenScribe remembers across meetings: every action item, open question and parked item with
/// its status, recurring topic threads, and logged decisions. Rebuilt per meeting on ingest, so
/// re-summarizing a meeting replaces its entries instead of duplicating them.
public struct MeetingMemory: Codable, Equatable, Sendable {
    public enum ItemKind: String, Codable, Sendable { case action, question, parked }
    public enum ItemStatus: String, Codable, Sendable { case open, resolved, dropped }

    public struct TicketRef: Codable, Equatable, Sendable {
        public var platform: MeetingInsights.TicketPlatform
        public var key: String
        public var url: String
        public init(platform: MeetingInsights.TicketPlatform, key: String, url: String) { self.platform = platform; self.key = key; self.url = url }
    }

    public struct Item: Codable, Equatable, Sendable, Identifiable {
        public var id: String { ref }
        /// "<meetingID>/<itemID>".
        public var ref: String
        public var kind: ItemKind
        public var text: String
        public var owner: String?
        public var due: String?
        public var status: ItemStatus
        public var meetingID: String
        public var meetingTitle: String
        public var meetingDate: Date
        public var at: Double?
        public var people: [String]
        public var resolvedIn: String?
        public var ticket: TicketRef?
    }

    public struct Occurrence: Codable, Equatable, Sendable {
        public var meetingID: String
        public var meetingTitle: String
        public var date: Date
        public var topicID: String
        public var title: String
        public var start: Double
    }

    public struct TopicThread: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var keywords: [String]
        public var occurrences: [Occurrence]
        public var people: [String]
    }

    public struct DecisionRecord: Codable, Equatable, Sendable, Identifiable {
        public var id: String { ref }
        public var ref: String
        public var text: String
        public var meetingID: String
        public var meetingTitle: String
        public var date: Date
        public var at: Double?
        public var topicTitle: String?
        public var threadID: String?
        public var people: [String]
    }

    public var items: [Item] = []
    public var threads: [TopicThread] = []
    public var decisions: [DecisionRecord] = []

    public init() {}

    /// Identity used to match people across meetings: a lowercased email, otherwise the folded name.
    public static func personKey(name: String?, email: String?) -> String? {
        if let email = email?.trimmingCharacters(in: .whitespaces).lowercased(), email.contains("@") { return email }
        guard let name, !name.isEmpty else { return nil }
        return AttendanceMatcher.normalize(name)
    }

    public static func keys(for attendees: [MeetingInsights.Attendee], invitees: [Invitee]) -> [String] {
        var keys = Set<String>()
        for attendee in attendees where attendee.attended {
            if let key = personKey(name: attendee.name, email: attendee.email) { keys.insert(key) }
            if attendee.email != nil, let name = personKey(name: attendee.name, email: nil) { keys.insert(name) }
        }
        for invitee in invitees {
            if let key = personKey(name: invitee.name, email: invitee.email) { keys.insert(key) }
            if let name = personKey(name: invitee.name, email: nil) { keys.insert(name) }
        }
        return keys.sorted()
    }

    // MARK: - Ingest

    public mutating func ingest(meetingID: String, title: String, date: Date, invitees: [Invitee], insights: MeetingInsights) {
        let people = Self.keys(for: insights.attendees, invitees: invitees)
        let previousTickets = Dictionary(items.filter { $0.meetingID == meetingID }.compactMap { item in item.ticket.map { (item.ref, $0) } },
                                         uniquingKeysWith: { first, _ in first })
        items.removeAll { $0.meetingID == meetingID }
        decisions.removeAll { $0.meetingID == meetingID }
        for index in threads.indices { threads[index].occurrences.removeAll { $0.meetingID == meetingID } }
        threads.removeAll { $0.occurrences.isEmpty }
        // Earlier items this meeting had resolved go back to open before its resolutions are re-applied.
        for index in items.indices where items[index].resolvedIn == meetingID { items[index].status = .open; items[index].resolvedIn = nil }

        var threadForTopic: [String: String] = [:]
        for topic in insights.topics {
            let occurrence = Occurrence(meetingID: meetingID, meetingTitle: title, date: date, topicID: topic.id, title: topic.title, start: topic.start)
            if let link = topic.recurringTopicId, let index = threads.firstIndex(where: { $0.id == link }) {
                threads[index].occurrences.append(occurrence)
                threads[index].keywords = Array(Set(threads[index].keywords + Self.keywords(topic.title + " " + topic.summary))).sorted()
                threads[index].people = Array(Set(threads[index].people + people)).sorted()
                threadForTopic[topic.id] = link
            } else {
                let id = "rt-" + String(UUID().uuidString.prefix(8)).lowercased()
                threads.append(TopicThread(id: id, title: topic.title, keywords: Self.keywords(topic.title + " " + topic.summary),
                                           occurrences: [occurrence], people: people))
                threadForTopic[topic.id] = id
            }
        }
        let topicTitles = Dictionary(insights.topics.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        for decision in insights.decisions {
            decisions.append(DecisionRecord(ref: "\(meetingID)/\(decision.id)", text: decision.text, meetingID: meetingID, meetingTitle: title,
                                            date: date, at: decision.at, topicTitle: decision.topicId.flatMap { topicTitles[$0] },
                                            threadID: decision.topicId.flatMap { threadForTopic[$0] }, people: people))
        }
        func add(_ kind: ItemKind, id: String, text: String, owner: String?, due: String?, at: Double?) {
            let ref = "\(meetingID)/\(id)"
            items.append(Item(ref: ref, kind: kind, text: text, owner: owner, due: due, status: .open, meetingID: meetingID, meetingTitle: title,
                              meetingDate: date, at: at, people: people, resolvedIn: nil, ticket: previousTickets[ref]))
        }
        for action in insights.actionItems {
            // A repeated item keeps living under its original reference instead of being duplicated.
            if let origin = action.carriedOverFrom, items.contains(where: { $0.ref == origin }) { continue }
            add(.action, id: action.id, text: action.text, owner: action.owner, due: action.due, at: action.at)
        }
        for question in insights.openQuestions { add(.question, id: question.id, text: question.text, owner: question.raisedBy, due: nil, at: question.at) }
        for parked in insights.parkingLot { add(.parked, id: parked.id, text: parked.text, owner: nil, due: nil, at: parked.at) }
        for resolution in insights.carryOverResolutions {
            guard let index = items.firstIndex(where: { $0.ref == resolution.itemRef && $0.meetingID != meetingID }) else { continue }
            switch resolution.status {
            case .resolved: items[index].status = .resolved; items[index].resolvedIn = meetingID
            case .dropped: items[index].status = .dropped; items[index].resolvedIn = meetingID
            case .stillOpen: break
            }
        }
    }

    public mutating func remove(meetingID: String) {
        items.removeAll { $0.meetingID == meetingID }
        decisions.removeAll { $0.meetingID == meetingID }
        for index in items.indices where items[index].resolvedIn == meetingID { items[index].status = .open; items[index].resolvedIn = nil }
        for index in threads.indices { threads[index].occurrences.removeAll { $0.meetingID == meetingID } }
        threads.removeAll { $0.occurrences.isEmpty }
    }

    public mutating func attachTicket(_ ticket: TicketRef, to ref: String) {
        guard let index = items.firstIndex(where: { $0.ref == ref }) else { return }
        items[index].ticket = ticket
    }

    public mutating func setStatus(_ status: ItemStatus, for ref: String) {
        guard let index = items.firstIndex(where: { $0.ref == ref }) else { return }
        items[index].status = status
    }

    // MARK: - Recall

    /// Open items from earlier meetings that shared at least one person with this one.
    public func carryOver(people: [String], before date: Date, limit: Int = 25) -> [InsightsContext.CarriedItem] {
        let wanted = Set(people)
        return items.filter { $0.status == .open && $0.meetingDate < date && !wanted.isDisjoint(with: $0.people) }
            .sorted { $0.meetingDate > $1.meetingDate }.prefix(limit)
            .map { .init(ref: $0.ref, kind: $0.kind.rawValue, text: $0.text, owner: $0.owner, due: $0.due, meetingTitle: $0.meetingTitle, meetingDate: $0.meetingDate) }
    }

    /// Earlier topic threads that look related to this transcript (shared keywords, boosted by shared people).
    public func topicCandidates(transcript: String, people: [String], before date: Date, limit: Int = 12) -> [InsightsContext.TopicCandidate] {
        let words = Set(Self.keywords(transcript, limit: 400))
        let wanted = Set(people)
        let scored: [(TopicThread, Double)] = threads.compactMap { thread in
            guard let last = thread.occurrences.map(\.date).max(), last < date else { return nil }
            let shared = Set(thread.keywords).intersection(words).count
            guard shared > 0 else { return nil }
            let overlap = Double(shared) / Double(max(1, min(thread.keywords.count, 12)))
            let social = wanted.isDisjoint(with: thread.people) ? 0 : 0.25
            return (thread, overlap + social)
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map { thread, _ in
            .init(threadId: thread.id, title: thread.title, lastDiscussed: thread.occurrences.map(\.date).max() ?? date,
                  meetingCount: Set(thread.occurrences.map(\.meetingID)).count,
                  recentDecisions: decisions.filter { $0.threadID == thread.id }.sorted { $0.date > $1.date }.prefix(3).map(\.text))
        }
    }

    public func threadMeetingCount(_ id: String?) -> Int {
        guard let id, let thread = threads.first(where: { $0.id == id }) else { return 0 }
        return Set(thread.occurrences.map(\.meetingID)).count
    }

    private static let stopwords: Set<String> = ["the", "and", "for", "that", "this", "with", "you", "are", "was", "but", "not", "have", "has", "will",
        "can", "just", "like", "yeah", "okay", "so", "we", "our", "they", "them", "what", "when", "then", "there", "about", "from", "into", "also",
        "its", "it's", "i'm", "don't", "need", "going", "think", "know", "really", "right", "sure", "maybe", "some", "more", "one", "two", "get",
        "got", "let", "lets", "let's", "would", "could", "should", "been", "being", "which", "who", "how", "all", "any", "out", "see", "said",
        "discussion", "discussed", "meeting", "team", "hai", "toh", "aur", "kya", "nahi", "matlab"]

    /// Content words, most frequent first.
    public static func keywords(_ text: String, limit: Int = 24) -> [String] {
        var counts: [String: Int] = [:]
        for raw in text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted) where raw.count >= 3 && !stopwords.contains(raw) {
            let word = raw.count > 4 && raw.hasSuffix("s") ? String(raw.dropLast()) : raw
            if word.allSatisfy(\.isNumber) { continue }
            counts[word, default: 0] += 1
        }
        return counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(limit).map(\.key)
    }
}

/// Loads and saves `MeetingMemory` as one JSON file, atomically.
public final class MeetingMemoryStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(root: URL) { url = root.appendingPathComponent("MeetingMemory", isDirectory: true).appendingPathComponent("memory.json") }

    public func load() -> MeetingMemory {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return MeetingMemory() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(MeetingMemory.self, from: data)) ?? MeetingMemory()
    }

    public func update(_ change: (inout MeetingMemory) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var memory: MeetingMemory
        if let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            memory = (try? decoder.decode(MeetingMemory.self, from: data)) ?? MeetingMemory()
        } else { memory = MeetingMemory() }
        change(&memory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(memory).write(to: url, options: .atomic)
    }
}
