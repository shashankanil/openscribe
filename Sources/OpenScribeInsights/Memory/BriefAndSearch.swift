import Foundation

/// What to know before a meeting, built locally from memory (no AI needed, so it works offline and
/// when Claude Code is unavailable).
public struct MeetingBrief: Equatable, Sendable {
    public struct PastMeeting: Equatable, Sendable { public var id: String; public var title: String; public var date: Date }
    public var title: String
    public var start: Date
    public var invitees: [Invitee]
    public var openActions: [MeetingMemory.Item]
    public var openQuestions: [MeetingMemory.Item]
    public var parked: [MeetingMemory.Item]
    public var recentDecisions: [MeetingMemory.DecisionRecord]
    public var recurringThreads: [MeetingMemory.TopicThread]
    public var pastMeetings: [PastMeeting]

    public var isEmpty: Bool { openActions.isEmpty && openQuestions.isEmpty && parked.isEmpty && recentDecisions.isEmpty && recurringThreads.isEmpty }

    /// One line for the notification, e.g. "3 open action items, 1 open question and 2 recent decisions with these people."
    public var headline: String {
        var parts: [String] = []
        func count(_ n: Int, _ singular: String, _ plural: String) { if n > 0 { parts.append("\(n) \(n == 1 ? singular : plural)") } }
        count(openActions.count, "open action item", "open action items")
        count(openQuestions.count, "open question", "open questions")
        count(recentDecisions.count, "recent decision", "recent decisions")
        guard !parts.isEmpty else { return "No open items with these people." }
        let list = parts.count == 1 ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        return list + " with these people."
    }
}

public enum BriefBuilder {
    public static func build(title: String, start: Date, invitees: [Invitee], memory: MeetingMemory, decisionWindowDays: Int = 30) -> MeetingBrief {
        var people = Set<String>()
        for invitee in invitees where !invitee.isCurrentUser {
            if let key = MeetingMemory.personKey(name: invitee.name, email: invitee.email) { people.insert(key) }
            if let key = MeetingMemory.personKey(name: invitee.name, email: nil) { people.insert(key) }
        }
        let shares = { (keys: [String]) in !people.isDisjoint(with: keys) }
        let earlier = memory.items.filter { $0.meetingDate < start && shares($0.people) && $0.status == .open }
        let overdueFirst: (MeetingMemory.Item, MeetingMemory.Item) -> Bool = { a, b in
            switch (a.due, b.due) {
            case let (x?, y?): return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.meetingDate > b.meetingDate
            }
        }
        let cutoff = start.addingTimeInterval(-Double(decisionWindowDays) * 86_400)
        let decisions = memory.decisions.filter { $0.date < start && $0.date >= cutoff && shares($0.people) }.sorted { $0.date > $1.date }
        let threads = memory.threads.filter { thread in
            shares(thread.people) && Set(thread.occurrences.map(\.meetingID)).count >= 2 && thread.occurrences.contains { $0.date < start }
        }.sorted { Set($0.occurrences.map(\.meetingID)).count > Set($1.occurrences.map(\.meetingID)).count }
        var seen = Set<String>()
        let past = (memory.items.map { ($0.meetingID, $0.meetingTitle, $0.meetingDate, $0.people) }
                    + memory.decisions.map { ($0.meetingID, $0.meetingTitle, $0.date, $0.people) })
            .filter { $0.2 < start && shares($0.3) }
            .sorted { $0.2 > $1.2 }
            .filter { seen.insert($0.0).inserted }
            .prefix(5).map { MeetingBrief.PastMeeting(id: $0.0, title: $0.1, date: $0.2) }
        return MeetingBrief(title: title, start: start, invitees: invitees,
                            openActions: earlier.filter { $0.kind == .action }.sorted(by: overdueFirst),
                            openQuestions: earlier.filter { $0.kind == .question },
                            parked: earlier.filter { $0.kind == .parked },
                            recentDecisions: Array(decisions.prefix(5)), recurringThreads: Array(threads.prefix(5)), pastMeetings: Array(past))
    }
}

/// Search across meetings by topic, person or decision.
public enum MeetingSearch {
    public enum Kind: String, Sendable, CaseIterable { case topic, decision, action, question }

    public struct Hit: Equatable, Sendable {
        public var kind: Kind
        public var text: String
        public var meetingID: String
        public var meetingTitle: String
        public var date: Date
        public var at: Double?
        public var threadMeetingCount: Int
        public var score: Double
    }

    /// `query` matches words (prefixes allowed); `person` limits results to meetings that included them.
    public static func search(_ query: String, person: String? = nil, kinds: Set<Kind> = Set(Kind.allCases), memory: MeetingMemory, limit: Int = 30) -> [Hit] {
        let terms = query.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 }
        let personKeys: Set<String> = person.map { p in Set([MeetingMemory.personKey(name: p, email: nil), MeetingMemory.personKey(name: nil, email: p)].compactMap { $0 }) } ?? []
        func involves(_ keys: [String], owner: String? = nil) -> Bool {
            guard !personKeys.isEmpty else { return true }
            if let owner, let key = MeetingMemory.personKey(name: owner, email: nil), personKeys.contains(where: { key.hasPrefix($0) || $0.hasPrefix(key) }) { return true }
            return keys.contains { key in personKeys.contains { key == $0 || key.hasPrefix($0 + " ") } }
        }
        func score(_ text: String) -> Double {
            guard !terms.isEmpty else { return personKeys.isEmpty ? 0 : 0.5 }
            let words = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            var total = 0.0
            for term in terms {
                if words.contains(term) { total += 1 } else if words.contains(where: { $0.hasPrefix(term) }) { total += 0.6 } else { return 0 }
            }
            return total / Double(terms.count)
        }
        var hits: [Hit] = []
        if kinds.contains(.topic) {
            for thread in memory.threads where involves(thread.people) {
                let count = Set(thread.occurrences.map(\.meetingID)).count
                for occurrence in thread.occurrences {
                    let s = score(occurrence.title + " " + thread.keywords.joined(separator: " "))
                    if s > 0 { hits.append(Hit(kind: .topic, text: occurrence.title, meetingID: occurrence.meetingID, meetingTitle: occurrence.meetingTitle,
                                               date: occurrence.date, at: occurrence.start, threadMeetingCount: count, score: s + 0.1)) }
                }
            }
        }
        if kinds.contains(.decision) {
            for decision in memory.decisions where involves(decision.people) {
                let s = score(decision.text + " " + (decision.topicTitle ?? ""))
                if s > 0 { hits.append(Hit(kind: .decision, text: decision.text, meetingID: decision.meetingID, meetingTitle: decision.meetingTitle,
                                           date: decision.date, at: decision.at, threadMeetingCount: memory.threadMeetingCount(decision.threadID), score: s + 0.2)) }
            }
        }
        for item in memory.items where involves(item.people, owner: item.owner) {
            let kind: Kind = item.kind == .action ? .action : .question
            guard kinds.contains(kind) else { continue }
            let s = score(item.text + " " + (item.owner ?? ""))
            if s > 0 { hits.append(Hit(kind: kind, text: item.text, meetingID: item.meetingID, meetingTitle: item.meetingTitle,
                                       date: item.meetingDate, at: item.at, threadMeetingCount: 0, score: s)) }
        }
        return Array(hits.sorted { $0.score == $1.score ? $0.date > $1.date : $0.score > $1.score }.prefix(limit))
    }
}

/// When to prepare a pre-meeting brief: once per event, `leadMinutes` before it starts, and never for an
/// event that has already started.
public enum BriefSchedule {
    public static func due(events: [(id: String, start: Date)], leadMinutes: Int, now: Date, prepared: Set<String>) -> [String] {
        guard leadMinutes > 0 else { return [] }
        let lead = TimeInterval(leadMinutes * 60)
        return events.filter { !prepared.contains($0.id) && $0.start > now && $0.start.timeIntervalSince(now) <= lead }.map(\.id)
    }
}
