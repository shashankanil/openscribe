import Foundation
import OpenScribeContext

/// MCP tools a summary session can call to check evidence instead of guessing: exact transcript
/// windows, who spoke when, measured audio cues, and earlier meetings. Served by
/// `openscribe-mcp --evidence <workspace>` over stdio. Everything returned is already redacted;
/// raw audio never leaves the Mac.
public final class EvidenceServer {
    public static let serverName = "openscribe-evidence"
    private let transcript: InsightsTranscript
    private let context: InsightsContext?
    private let memory: MeetingMemory
    private let redactor: Redactor?

    public init(transcript: InsightsTranscript, context: InsightsContext?, memory: MeetingMemory, redactor: Redactor?) {
        self.transcript = transcript
        self.context = context
        self.memory = memory
        self.redactor = redactor
    }

    /// Loads a prepared workspace (see `InsightsWorkspace`).
    public convenience init(workspace: URL, memory: MeetingMemory, redactor: Redactor?) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let transcript = try decoder.decode(InsightsTranscript.self, from: Data(contentsOf: workspace.appendingPathComponent("transcript.json")))
        let context = try? decoder.decode(InsightsContext.self, from: Data(contentsOf: workspace.appendingPathComponent("context.json")))
        self.init(transcript: transcript, context: context, memory: memory, redactor: redactor)
    }

    public static var toolDefinitions: [JSONValue] {
        let window: JSONValue = ["type": "object", "properties": ["start": ["type": "number", "description": "Seconds from the start"],
                                                                   "end": ["type": "number", "description": "Seconds from the start"]],
                                 "required": ["start", "end"]]
        return [
            ["name": "transcript_window", "description": "Transcript lines between two times, with speaker ids and languages.", "inputSchema": window],
            ["name": "speaker_turns", "description": "Who spoke when between two times, from on-device diarization.", "inputSchema": window],
            ["name": "audio_cues", "description": "Measured silences, overlapping speech and loud or quiet stretches between two times.", "inputSchema": window],
            ["name": "search_meetings", "description": "Search earlier meetings' topics, decisions and action items by words and/or a person.",
             "inputSchema": ["type": "object", "properties": ["query": ["type": "string"], "person": ["type": "string"]]]],
        ]
    }

    public func call(_ name: String, arguments: [String: JSONValue]) -> (text: String, isError: Bool) {
        let start = arguments["start"].flatMap(MeetingInsights.seconds) ?? 0
        let end = arguments["end"].flatMap(MeetingInsights.seconds) ?? transcript.duration
        switch name {
        case "transcript_window":
            let entries = transcript.entries.filter { $0.end > start && $0.start < end }
            let window = InsightsTranscript(entries: entries, duration: transcript.duration, turns: transcript.turns)
            return (entries.isEmpty ? "No speech between those times." : window.markdown, false)
        case "speaker_turns":
            let turns = transcript.turns.filter { $0.end > start && $0.start < end }
            guard !turns.isEmpty else { return ("No diarized turns between those times.", false) }
            return (turns.map { "\(InsightsTranscript.stamp($0.start))–\(InsightsTranscript.stamp($0.end)) \($0.speakerId) (\($0.track))" }.joined(separator: "\n"), false)
        case "audio_cues":
            let cues = (context?.audioCues ?? []).filter { $0.end > start && $0.start < end }
            guard !cues.isEmpty else { return ("No notable audio cues between those times.", false) }
            return (cues.map { "\(InsightsTranscript.stamp($0.start))–\(InsightsTranscript.stamp($0.end)) \($0.kind.rawValue) \(String(format: "%.1f", $0.value))" }
                .joined(separator: "\n"), false)
        case "search_meetings":
            let query = arguments["query"]?.stringValue ?? ""
            let person = arguments["person"]?.stringValue
            guard !query.isEmpty || person != nil else { return ("Give a query, a person, or both.", true) }
            let before = context?.meetingDate ?? .distantFuture
            let hits = MeetingSearch.search(query, person: person, memory: memory).filter { $0.date < before }.prefix(15)
            guard !hits.isEmpty else { return ("No earlier meetings matched.", false) }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            let text = hits.map { "\($0.kind.rawValue): \($0.text) — \($0.meetingTitle), \(formatter.string(from: $0.date))" }.joined(separator: "\n")
            return (redactor?.redact(text).text ?? text, false)
        default:
            return ("Unknown tool \(name)", true)
        }
    }

    /// Handles one JSON-RPC line; nil for notifications.
    public func handle(line: String) -> String? {
        guard let data = line.data(using: .utf8), let message = try? JSONDecoder().decode(JSONValue.self, from: data),
              let method = message["method"]?.stringValue else {
            return JSONValue.object(["jsonrpc": "2.0", "id": .null, "error": ["code": -32700, "message": "Parse error"]]).serialized()
        }
        guard let id = message["id"], !id.isNull else { return nil }
        let result: JSONValue
        switch method {
        case "initialize":
            result = ["protocolVersion": message["params"]?["protocolVersion"] ?? "2025-06-18", "capabilities": ["tools": [:]],
                      "serverInfo": ["name": .string(Self.serverName), "version": "1"]]
        case "ping": result = [:]
        case "tools/list": result = ["tools": .array(Self.toolDefinitions)]
        case "tools/call":
            let name = message["params"]?["name"]?.stringValue ?? ""
            let output = call(name, arguments: message["params"]?["arguments"]?.objectValue ?? [:])
            result = ["content": [["type": "text", "text": .string(output.text)]], "isError": .bool(output.isError)]
        default:
            return JSONValue.object(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": .string("Method not found: \(method)")]]).serialized()
        }
        return JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).serialized()
    }
}
