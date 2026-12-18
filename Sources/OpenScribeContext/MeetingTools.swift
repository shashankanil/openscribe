import Foundation

/// Meeting-specific tools: listing meetings, decisions and action items with their structure, and
/// reading a transcript in pages or around words. All read-only and offline.
extension ContextTools {
    static let readOnlyAnnotations: JSONValue = ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]

    static var meetingToolDefinitions: [JSONValue] {
        [
            [
                "name": "list_meetings",
                "title": "List meetings",
                "description": "List recorded meetings started in the last `days` days, newest first: id, title, date, duration, status, and what each has (summary, notes, transcript, counts of decisions and open action items). Filter by words in the title, notes or summary with `query`. Use the id with `get_meeting`, `get_transcript`, `list_decisions` or `list_action_items`.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "Only meetings whose title, notes or summary contain all these words."],
                        "days": ["type": "integer", "minimum": 1, "default": 30, "description": "Look-back window in days."],
                        "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20, "description": "Maximum meetings."],
                    ],
                ],
                "outputSchema": [
                    "type": "object",
                    "properties": ["meetings": ["type": "array", "items": meetingListItemSchema]],
                    "required": ["meetings"],
                ],
                "annotations": readOnlyAnnotations,
            ],
            [
                "name": "list_decisions",
                "title": "List meeting decisions",
                "description": "List decisions recorded in meeting summaries, newest meeting first, with the meeting id, title, date, topic and the time in the recording. Narrow with `meetingId`, or with `query` (words matched against the decision, its topic and the meeting title). Decisions are explicit agreements from the summary; nothing is inferred here.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "meetingId": ["type": "string", "description": "Only this meeting."],
                        "query": ["type": "string", "description": "Only decisions matching all these words."],
                        "days": ["type": "integer", "minimum": 1, "default": 90, "description": "Look-back window in days (ignored with `meetingId`)."],
                        "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50, "description": "Maximum decisions."],
                    ],
                ],
                "outputSchema": [
                    "type": "object",
                    "properties": ["decisions": ["type": "array", "items": decisionItemSchema]],
                    "required": ["decisions"],
                ],
                "annotations": readOnlyAnnotations,
            ],
            [
                "name": "get_transcript",
                "title": "Get a meeting transcript",
                "description": "Read a meeting's transcript as timestamped passages. Use `query` to get only passages containing all the words (with `context` neighbouring passages), `from`/`to` (\"mm:ss\" or seconds) for passages starting in a stretch of the recording, and `cursor` (from `nextCursor`) to page through long transcripts.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string", "description": "Meeting id."],
                        "query": ["type": "string", "description": "Only passages containing all these words."],
                        "context": ["type": "integer", "minimum": 0, "maximum": 5, "default": 1, "description": "Passages to include around each match."],
                        "from": ["type": ["string", "number"], "description": "Start of the stretch, \"mm:ss\", \"h:mm:ss\" or seconds."],
                        "to": ["type": ["string", "number"], "description": "End of the stretch, \"mm:ss\", \"h:mm:ss\" or seconds."],
                        "cursor": ["type": "integer", "minimum": 0, "description": "Passage index to continue from (`nextCursor`)."],
                        "maxCharacters": ["type": "integer", "minimum": 1_000, "maximum": 60_000, "default": 20_000, "description": "Size of one page."],
                    ],
                    "required": ["id"],
                ],
                "outputSchema": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string"],
                        "title": ["type": "string"],
                        "passages": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "index": ["type": "integer"], "timestamp": ["type": "string"], "seconds": ["type": "number"],
                                    "speaker": ["type": "string"], "text": ["type": "string"],
                                ],
                                "required": ["index", "timestamp", "seconds", "speaker", "text"],
                            ],
                        ],
                        "totalPassages": ["type": "integer"],
                        "matchedPassages": ["type": "integer"],
                        "nextCursor": ["type": ["integer", "null"]],
                    ],
                    "required": ["id", "title", "passages", "totalPassages", "matchedPassages", "nextCursor"],
                ],
                "annotations": readOnlyAnnotations,
            ],
        ]
    }

    static var actionItemSchema: JSONValue {
        [
            "type": "object",
            "properties": [
                "text": ["type": "string"],
                "meetingId": ["type": "string"],
                "meetingTitle": ["type": "string"],
                "meetingDate": dateTime,
                "id": ["type": "string"],
                "owner": nullableString,
                "due": nullableString,
                "dueText": nullableString,
                "status": ["type": "string", "enum": ["open", "resolved", "dropped"]],
                "ticket": nullableString,
                "topic": nullableString,
                "timestamp": nullableString,
            ],
            "required": ["text", "meetingId", "meetingTitle", "meetingDate"],
        ]
    }

    static var decisionItemSchema: JSONValue {
        [
            "type": "object",
            "properties": [
                "text": ["type": "string"],
                "meetingId": ["type": "string"],
                "meetingTitle": ["type": "string"],
                "meetingDate": dateTime,
                "topic": nullableString,
                "timestamp": nullableString,
            ],
            "required": ["text", "meetingId", "meetingTitle", "meetingDate"],
        ]
    }

    static var meetingListItemSchema: JSONValue {
        [
            "type": "object",
            "properties": [
                "id": ["type": "string"],
                "title": ["type": "string"],
                "createdAt": dateTime,
                "durationSeconds": ["type": "number"],
                "status": ["type": "string"],
                "hasSummary": ["type": "boolean"],
                "hasNotes": ["type": "boolean"],
                "hasTranscript": ["type": "boolean"],
                "decisionCount": ["type": "integer"],
                "actionItemCount": ["type": "integer"],
                "openActionItemCount": ["type": "integer"],
                "overview": nullableString,
            ],
            "required": ["id", "title", "createdAt", "durationSeconds", "status", "hasSummary", "hasNotes", "hasTranscript",
                         "decisionCount", "actionItemCount", "openActionItemCount"],
        ]
    }

    // MARK: Helpers

    /// Lowercased, diacritic-free words for simple "contains all words" filters.
    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    static func matchesAll(_ query: [String], in haystack: String) -> Bool {
        guard !query.isEmpty else { return true }
        let folded = haystack.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return query.allSatisfy { folded.contains($0) }
    }

    static func optionalQuery(_ arguments: [String: JSONValue]) throws -> [String] {
        guard let raw = arguments["query"], !raw.isNull else { return [] }
        guard let text = raw.stringValue else { throw ArgumentError.message("`query` must be a string.") }
        return words(text)
    }

    static func stamp(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        let total = Int(seconds)
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// Seconds from a number, a numeric string or "mm:ss" / "h:mm:ss".
    static func seconds(_ value: JSONValue?, _ key: String) throws -> Double? {
        guard let value, !value.isNull else { return nil }
        switch value {
        case .int(let number): return Double(max(0, number))
        case .double(let number) where number.isFinite: return max(0, number)
        default: break
        }
        if let text = value.stringValue?.trimmingCharacters(in: CharacterSet(charactersIn: " []")) {
            if let number = Double(text) { return max(0, number) }
            let parts = text.split(separator: ":").map { Double($0) }
            if (2...3).contains(parts.count), parts.allSatisfy({ $0 != nil }) { return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 } }
        }
        throw ArgumentError.message("`\(key)` must be seconds or a time like \"12:30\".")
    }

    static func meeting(_ arguments: [String: JSONValue], library: ContextLibrary, key: String = "id") throws -> ContextDocument {
        let id = try requiredString(arguments, key)
        guard let document = library.document(id: id), document.kind == .meeting else {
            if library.document(id: id) != nil { throw ArgumentError.message("\(id) is a note, not a meeting. Use `fetch` instead.") }
            throw ArgumentError.message("No meeting with id \(id). Use `list_meetings` or `search` with kind \"meeting\" to find ids.")
        }
        return document
    }

    /// Action items for a meeting: structured ones when the summary has them, else the plain list.
    static func actionItems(for meeting: ContextDocument, library: ContextLibrary) -> [MeetingHighlights.ActionItem] {
        if let items = library.meetingInfo[meeting.id]?.highlights?.actionItems, !items.isEmpty { return items }
        return meeting.actionItems.enumerated().map {
            .init(id: "a\($0.offset + 1)", text: $0.element, owner: nil, due: nil, dueText: nil, at: nil, status: "open", ticket: nil, topic: nil)
        }
    }

    static func actionItemJSON(_ item: MeetingHighlights.ActionItem, meeting: ContextDocument) -> JSONValue {
        [
            "text": .string(item.text), "meetingId": .string(meeting.id), "meetingTitle": .string(meeting.title),
            "meetingDate": .string(ContextDate.string(meeting.createdAt)), "id": .string(item.id),
            "owner": item.owner.map(JSONValue.string) ?? .null, "due": item.due.map(JSONValue.string) ?? .null,
            "dueText": item.dueText.map(JSONValue.string) ?? .null, "status": .string(item.status),
            "ticket": item.ticket.map(JSONValue.string) ?? .null, "topic": item.topic.map(JSONValue.string) ?? .null,
            "timestamp": stamp(item.at).map(JSONValue.string) ?? .null,
        ]
    }

    static func actionItemLine(_ item: MeetingHighlights.ActionItem) -> String {
        var details: [String] = []
        if let owner = item.owner { details.append("owner: \(owner)") }
        if let due = item.due ?? item.dueText { details.append("due: \(due)") }
        if item.status != "open" { details.append(item.status) }
        if let ticket = item.ticket { details.append("ticket: \(ticket)") }
        if let stamp = stamp(item.at) { details.append("at \(stamp)") }
        let box = item.status == "open" ? "[ ]" : "[x]"
        return "- \(box) \(item.text)" + (details.isEmpty ? "" : " (\(details.joined(separator: " · ")))")
    }

    static func decisionJSON(_ decision: MeetingHighlights.Decision, meeting: ContextDocument) -> JSONValue {
        [
            "text": .string(decision.text), "meetingId": .string(meeting.id), "meetingTitle": .string(meeting.title),
            "meetingDate": .string(ContextDate.string(meeting.createdAt)), "topic": decision.topic.map(JSONValue.string) ?? .null,
            "timestamp": stamp(decision.at).map(JSONValue.string) ?? .null,
        ]
    }

    static func highlightsJSON(_ highlights: MeetingHighlights?, meeting: ContextDocument, library: ContextLibrary) -> [String: JSONValue] {
        let items = actionItems(for: meeting, library: library)
        func open(_ list: [MeetingHighlights.OpenItem]) -> JSONValue {
            .array(list.map { ["text": .string($0.text), "raisedBy": $0.raisedBy.map(JSONValue.string) ?? .null,
                               "timestamp": stamp($0.at).map(JSONValue.string) ?? .null] })
        }
        return [
            "overview": highlights?.overview.map(JSONValue.string) ?? .null,
            "topics": .array((highlights?.topics ?? []).map {
                ["title": .string($0.title), "summary": .string($0.summary), "start": stamp($0.start).map(JSONValue.string) ?? .null,
                 "end": stamp($0.end).map(JSONValue.string) ?? .null]
            }),
            "decisions": .array((highlights?.decisions ?? []).map { decisionJSON($0, meeting: meeting) }),
            "actionItemDetails": .array(items.map { actionItemJSON($0, meeting: meeting) }),
            "openQuestions": open(highlights?.openQuestions ?? []),
            "deferred": open(highlights?.deferred ?? []),
            "summarySource": .string(library.meetingInfo[meeting.id]?.summaryEdited == true ? "edited" : highlights?.source.rawValue ?? (meeting.summary == nil ? "none" : "summary")),
        ]
    }

    // MARK: list_meetings

    static func listMeetings(_ arguments: [String: JSONValue], library: ContextLibrary, now: Date) -> Result {
        guarded {
            let query = try optionalQuery(arguments)
            let days = try integer(arguments, "days", default: 30, range: 1...36_500)
            let limit = try integer(arguments, "limit", default: 20, range: 1...100)
            let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
            let meetings = library.documents
                .filter { !$0.deleted && $0.kind == .meeting && $0.createdAt >= cutoff }
                .filter { matchesAll(query, in: [$0.title, $0.body, $0.summary ?? ""].joined(separator: "\n")) }
                .sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
                .prefix(limit)
            var rows: [JSONValue] = []
            var lines = ["\(meetings.count) meeting\(meetings.count == 1 ? "" : "s") in the last \(days) day\(days == 1 ? "" : "s")\(query.isEmpty ? "" : " matching the query")."]
            for meeting in meetings {
                let info = library.meetingInfo[meeting.id]
                let items = actionItems(for: meeting, library: library)
                let open = items.filter { $0.status == "open" }.count
                let decisions = info?.highlights?.decisions.count ?? 0
                let overview = info?.highlights?.overview.map { SearchIndex.excerpt($0, length: 300) }
                rows.append([
                    "id": .string(meeting.id), "title": .string(meeting.title), "createdAt": .string(ContextDate.string(meeting.createdAt)),
                    "durationSeconds": .double(meeting.durationSeconds), "status": .string(info?.status ?? "saved"),
                    "hasSummary": .bool(meeting.summary != nil), "hasNotes": .bool(!meeting.body.isEmpty), "hasTranscript": .bool(meeting.transcript != nil),
                    "decisionCount": .int(decisions), "actionItemCount": .int(items.count), "openActionItemCount": .int(open),
                    "overview": overview.map(JSONValue.string) ?? .null,
                ])
                var facts = ["id: \(meeting.id)", readable(meeting.createdAt)]
                if meeting.durationSeconds > 0 { facts.append(duration(meeting.durationSeconds)) }
                if let status = info?.status, status != "ready" { facts.append("status \(status)") }
                var has: [String] = []
                if meeting.summary != nil { has.append("summary") }
                if !meeting.body.isEmpty { has.append("notes") }
                if meeting.transcript != nil { has.append("transcript") }
                if decisions > 0 { has.append("\(decisions) decision\(decisions == 1 ? "" : "s")") }
                if !items.isEmpty { has.append("\(open)/\(items.count) action items open") }
                if !has.isEmpty { facts.append(has.joined(separator: ", ")) }
                var line = "\n## \(meeting.title)\n\n" + facts.joined(separator: " · ")
                if let overview { line += "\n\n" + overview }
                lines.append(line)
            }
            return Result(text: lines.joined(separator: "\n"), structured: ["meetings": .array(rows)], isError: false)
        }
    }

    // MARK: list_decisions

    static func listDecisions(_ arguments: [String: JSONValue], library: ContextLibrary, now: Date) -> Result {
        guarded {
            let query = try optionalQuery(arguments)
            let limit = try integer(arguments, "limit", default: 50, range: 1...200)
            let meetings: [ContextDocument]
            var scope: String
            if let raw = arguments["meetingId"], !raw.isNull {
                let meeting = try meeting(arguments, library: library, key: "meetingId")
                meetings = [meeting]
                scope = "in \(meeting.title)"
            } else {
                let days = try integer(arguments, "days", default: 90, range: 1...36_500)
                let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
                meetings = library.documents.filter { !$0.deleted && $0.kind == .meeting && $0.createdAt >= cutoff }
                    .sorted { $0.createdAt > $1.createdAt }
                scope = "from meetings in the last \(days) day\(days == 1 ? "" : "s")"
            }
            var rows: [JSONValue] = []
            var lines: [String] = []
            var meetingCount = 0
            for meeting in meetings where rows.count < limit {
                let decisions = (library.meetingInfo[meeting.id]?.highlights?.decisions ?? [])
                    .filter { matchesAll(query, in: [$0.text, $0.topic ?? "", meeting.title].joined(separator: "\n")) }
                guard !decisions.isEmpty else { continue }
                meetingCount += 1
                lines.append("\n## \(meeting.title) (\(readable(meeting.createdAt)), id: \(meeting.id))\n")
                for decision in decisions.prefix(limit - rows.count) {
                    rows.append(decisionJSON(decision, meeting: meeting))
                    var details: [String] = []
                    if let topic = decision.topic { details.append(topic) }
                    if let stamp = stamp(decision.at) { details.append("at \(stamp)") }
                    lines.append("- \(decision.text)" + (details.isEmpty ? "" : " (\(details.joined(separator: " · ")))"))
                }
            }
            if query.isEmpty == false { scope += " matching the query" }
            let header = "\(rows.count) decision\(rows.count == 1 ? "" : "s") \(scope)" + (meetingCount > 1 ? " across \(meetingCount) meetings." : ".")
            return Result(text: ([header] + lines).joined(separator: "\n"), structured: ["decisions": .array(rows)], isError: false)
        }
    }

    // MARK: get_transcript

    struct TranscriptPassage: Equatable {
        var seconds: Double
        var timestamp: String
        var speaker: String
        var text: String
    }

    /// Splits `ContextDocument.transcript` ("[mm:ss] Speaker\ntext" blocks) back into passages.
    static func passages(_ transcript: String) -> [TranscriptPassage] {
        transcript.components(separatedBy: "\n\n").compactMap { block in
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let lines = trimmed.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let head = String(lines[0])
            guard head.hasPrefix("["), let close = head.firstIndex(of: "]") else {
                return TranscriptPassage(seconds: 0, timestamp: "00:00", speaker: "", text: trimmed)
            }
            let stamp = String(head[head.index(after: head.startIndex)..<close])
            let parts = stamp.split(separator: ":").compactMap { Double($0) }
            let seconds = parts.reduce(0) { $0 * 60 + $1 }
            let speaker = head[head.index(after: close)...].trimmingCharacters(in: .whitespaces)
            let text = lines.count > 1 ? String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return TranscriptPassage(seconds: seconds, timestamp: stamp, speaker: speaker, text: text)
        }
    }

    static func getTranscript(_ arguments: [String: JSONValue], library: ContextLibrary) -> Result {
        guarded {
            let meeting = try meeting(arguments, library: library)
            let query = try optionalQuery(arguments)
            let context = try integer(arguments, "context", default: 1, range: 0...5)
            let cursor = try integer(arguments, "cursor", default: 0, range: 0...Int.max)
            let budget = try integer(arguments, "maxCharacters", default: 20_000, range: 1_000...transcriptLimit)
            let from = try seconds(arguments["from"], "from")
            let to = try seconds(arguments["to"], "to")
            guard let transcript = meeting.transcript else {
                let structured: JSONValue = ["id": .string(meeting.id), "title": .string(meeting.title), "passages": [],
                                             "totalPassages": 0, "matchedPassages": 0, "nextCursor": .null]
                return Result(text: "\(meeting.title) has no transcript yet.", structured: structured, isError: false)
            }
            let all = passages(transcript)
            var selected = Set<Int>()
            for (index, passage) in all.enumerated() {
                // Passages are matched by when they start; the two tracks interleave, so there's no reliable end time.
                if let from, passage.seconds < from { continue }
                if let to, passage.seconds > to { continue }
                guard matchesAll(query, in: passage.speaker + "\n" + passage.text) else { continue }
                if query.isEmpty { selected.insert(index) }
                else { for neighbour in max(0, index - context)...min(all.count - 1, index + context) { selected.insert(neighbour) } }
            }
            let matched = query.isEmpty ? selected.count : all.indices.filter { selected.contains($0) && matchesAll(query, in: all[$0].speaker + "\n" + all[$0].text) }.count
            let ordered = selected.sorted().filter { $0 >= cursor }
            var shown: [Int] = []
            var used = 0
            for index in ordered {
                let size = all[index].text.count + all[index].speaker.count + 12
                if !shown.isEmpty, used + size > budget { break }
                shown.append(index)
                used += size
            }
            let next = shown.last.flatMap { last in ordered.first { $0 > last } }
            var lines = ["# \(meeting.title) — transcript", "id: \(meeting.id) · \(all.count) passages"
                         + (query.isEmpty && from == nil && to == nil ? "" : " · \(matched) matching")]
            var previous: Int?
            var rows: [JSONValue] = []
            for index in shown {
                if let previous, index > previous + 1 { lines.append("…") }
                let passage = all[index]
                lines.append("[\(passage.timestamp)] \(passage.speaker)\n\(passage.text)")
                rows.append(["index": .int(index), "timestamp": .string(passage.timestamp), "seconds": .double(passage.seconds),
                             "speaker": .string(passage.speaker), "text": .string(passage.text)])
                previous = index
            }
            if shown.isEmpty { lines.append(query.isEmpty ? "_No passages in that range._" : "_No passages contain those words._") }
            if let next { lines.append("\n(More: call `get_transcript` with cursor: \(next).)") }
            let structured: JSONValue = ["id": .string(meeting.id), "title": .string(meeting.title), "passages": .array(rows),
                                         "totalPassages": .int(all.count), "matchedPassages": .int(matched),
                                         "nextCursor": next.map { JSONValue.int($0) } ?? .null]
            return Result(text: lines.joined(separator: "\n\n"), structured: structured, isError: false)
        }
    }
}
