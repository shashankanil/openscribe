import Foundation

/// Where explicit meeting decisions are logged. Decisions are context, not work items: they are never
/// sent to Linear, Jira or Plain. Obsidian is the first store; Notion is planned (docs/decisions.md) but not built.
public protocol DecisionStore: Sendable {
    var name: String { get }
    /// Writes (or rewrites) this meeting's decisions. Returns where they were written.
    @discardableResult
    func log(_ entry: DecisionLogEntry) throws -> URL
}

public struct DecisionLogEntry: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var text: String
        public var topic: String?
        public var at: Double?
        public var madeBy: [String]
        public init(text: String, topic: String? = nil, at: Double? = nil, madeBy: [String] = []) { self.text = text; self.topic = topic; self.at = at; self.madeBy = madeBy }
    }
    public var meetingID: String
    public var meetingTitle: String
    public var date: Date
    public var attendees: [String]
    public var decisions: [Item]
    public init(meetingID: String, meetingTitle: String, date: Date, attendees: [String], decisions: [Item]) {
        self.meetingID = meetingID; self.meetingTitle = meetingTitle; self.date = date; self.attendees = attendees; self.decisions = decisions
    }

    public init(meetingID: String, meetingTitle: String, date: Date, insights: MeetingInsights) {
        let topics = Dictionary(insights.topics.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        // Version 1 summaries give ids here; later ones arrive with the names already filled in.
        let names = Dictionary(insights.speakers.compactMap { speaker in speaker.name.map { (speaker.speakerId, $0) } }, uniquingKeysWith: { first, _ in first })
        self.init(meetingID: meetingID, meetingTitle: meetingTitle, date: date,
                  attendees: insights.attendees.filter(\.attended).map(\.name),
                  decisions: insights.decisions.map { decision in
                      Item(text: decision.sentence, topic: decision.topicId.flatMap { topics[$0] }, at: decision.at,
                           madeBy: decision.madeBy.map { names[$0] ?? $0 })
                  })
    }
}

/// Writes one Markdown note per meeting into a folder of an Obsidian vault, plus a running
/// "Decision Log.md". Only the block between OpenScribe's markers is ever rewritten, so anything the
/// user adds around it is kept.
public struct ObsidianDecisionStore: DecisionStore {
    public let name = "Obsidian"
    public let vault: URL
    public let folder: String
    public var calendar = Calendar(identifier: .gregorian)

    public init(vault: URL, folder: String = "Decisions") {
        self.vault = vault
        self.folder = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    public var directory: URL { folder.isEmpty ? vault : vault.appendingPathComponent(folder, isDirectory: true) }
    public var logURL: URL { directory.appendingPathComponent("Decision Log.md") }

    public func noteURL(for entry: DecisionLogEntry) -> URL {
        directory.appendingPathComponent("\(day(entry.date)) \(Self.sanitize(entry.meetingTitle)).md")
    }

    /// A vault is a folder Obsidian has opened (it contains `.obsidian`). Any folder works, but the
    /// settings screen warns when this is missing.
    public var looksLikeVault: Bool { FileManager.default.fileExists(atPath: vault.appendingPathComponent(".obsidian").path) }

    @discardableResult
    public func log(_ entry: DecisionLogEntry) throws -> URL {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vault.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: vault.path])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let note = noteURL(for: entry)
        let begin = "<!-- openscribe:decisions:begin -->", end = "<!-- openscribe:decisions:end -->"
        let block = begin + "\n" + list(entry) + "\n" + end
        let existing = try? String(contentsOf: note, encoding: .utf8)
        let body = existing.map { Self.replaceBlock(in: $0, begin: begin, end: end, with: block) } ?? (frontmatter(entry) + "# Decisions · \(entry.meetingTitle)\n\n" + block + "\n")
        try Data(body.utf8).write(to: note, options: .atomic)

        let logBegin = "<!-- openscribe:meeting:\(entry.meetingID):begin -->", logEnd = "<!-- openscribe:meeting:\(entry.meetingID):end -->"
        let noteLink = "[[\(note.deletingPathExtension().lastPathComponent)]]"
        let logBlock = entry.decisions.isEmpty ? "" : logBegin + "\n## \(day(entry.date)) · \(noteLink)\n" + list(entry) + "\n" + logEnd
        var log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? "# Decision Log\n\nDecisions logged by OpenScribe, newest first.\n"
        if log.contains(logBegin) {
            log = Self.replaceBlock(in: log, begin: logBegin, end: logEnd, with: logBlock)
        } else if !logBlock.isEmpty {
            // Newest first: insert after the heading paragraph.
            if let firstEntry = log.range(of: "<!-- openscribe:meeting:") { log.insert(contentsOf: logBlock + "\n\n", at: firstEntry.lowerBound) }
            else { log += "\n" + logBlock + "\n" }
        }
        try Data(log.utf8).write(to: logURL, options: .atomic)
        return note
    }

    func list(_ entry: DecisionLogEntry) -> String {
        guard !entry.decisions.isEmpty else { return "_No explicit decisions were recorded in this meeting._" }
        return entry.decisions.map { decision in
            var line = "- **\(decision.text)**"
            var details: [String] = []
            if let topic = decision.topic { details.append("topic: \(topic)") }
            if !decision.madeBy.isEmpty { details.append("by " + decision.madeBy.joined(separator: ", ")) }
            if let at = decision.at {
                details.append("[\(InsightsTranscript.stamp(at))](openscribe://meeting/\(entry.meetingID)?t=\(Int(at)))")
            }
            if !details.isEmpty { line += " — " + details.joined(separator: " · ") }
            return line
        }.joined(separator: "\n")
    }

    func frontmatter(_ entry: DecisionLogEntry) -> String {
        let attendees = entry.attendees.map { "\"\($0.replacingOccurrences(of: "\"", with: "'"))\"" }.joined(separator: ", ")
        return """
        ---
        type: decisions
        meeting: "\(entry.meetingTitle.replacingOccurrences(of: "\"", with: "'"))"
        date: \(day(entry.date))
        attendees: [\(attendees)]
        openscribe_meeting: \(entry.meetingID)
        tags: [decision, openscribe]
        ---


        """
    }

    func day(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func replaceBlock(in text: String, begin: String, end: String, with block: String) -> String {
        guard let start = text.range(of: begin), let finish = text.range(of: end, range: start.upperBound..<text.endIndex) else {
            return block.isEmpty ? text : text + (text.hasSuffix("\n") ? "\n" : "\n\n") + block + "\n"
        }
        var result = text
        result.replaceSubrange(start.lowerBound..<finish.upperBound, with: block)
        if block.isEmpty { result = result.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return result
    }

    /// File names Obsidian and macOS both accept.
    static func sanitize(_ title: String) -> String {
        let banned = CharacterSet(charactersIn: "/\\:*?\"<>|#^[]")
        let cleaned = title.components(separatedBy: banned).joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return cleaned.isEmpty ? "Meeting" : String(cleaned.prefix(80))
    }
}
