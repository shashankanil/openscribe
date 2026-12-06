import Foundation
import OpenScribeContext
@testable import OpenScribeInsights

/// An in-memory ACP agent. Each message OpenScribe sends goes to `handler`, which replies with `emit`.
final class ScriptedAgent: ACPTransport, @unchecked Sendable {
    let lines: AsyncThrowingStream<String, Error>
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private let lock = NSLock()
    private var _sent: [JSONValue] = []
    private var closed = false
    var handler: (JSONValue, ScriptedAgent) -> Void

    init(handler: @escaping (JSONValue, ScriptedAgent) -> Void) {
        (lines, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        self.handler = handler
    }

    var sent: [JSONValue] { lock.lock(); defer { lock.unlock() }; return _sent }
    func sent(_ method: String) -> [JSONValue] { sent.filter { $0["method"]?.stringValue == method } }
    var terminated: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    func send(_ line: String) throws {
        lock.lock()
        if closed { lock.unlock(); throw ACPError.closed(exitCode: nil, stderr: "") }
        let message = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        _sent.append(message)
        lock.unlock()
        handler(message, self)
    }

    func emit(_ value: JSONValue) { continuation.yield(value.serialized()) }
    func reply(to message: JSONValue, _ result: JSONValue) { emit(["jsonrpc": "2.0", "id": message["id"] ?? .null, "result": result]) }
    func fail(_ message: JSONValue, code: Int, _ text: String, data: JSONValue = .null) {
        emit(["jsonrpc": "2.0", "id": message["id"] ?? .null, "error": ["code": .int(code), "message": .string(text), "data": data]])
    }
    func update(_ update: JSONValue, session: String = "s1") {
        emit(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": .string(session), "update": update]])
    }
    func crash(exitCode: Int32 = 1, stderr: String = "") { continuation.finish(throwing: ACPError.closed(exitCode: exitCode, stderr: stderr)) }

    func terminate() {
        lock.lock(); closed = true; lock.unlock()
        continuation.finish()
    }

    /// A healthy agent that answers a prompt with `reply` streamed in two chunks.
    static func healthy(reply: String = "{\"topics\":[]}", onPrompt: ((JSONValue, ScriptedAgent) -> Void)? = nil) -> ScriptedAgent {
        ScriptedAgent { message, agent in
            switch message["method"]?.stringValue {
            case "initialize":
                agent.reply(to: message, ["protocolVersion": 1, "agentCapabilities": ["promptCapabilities": ["image": true, "embeddedContext": true]],
                                          "authMethods": [["id": "claude-login", "name": "Log in with Claude"]]])
            case "session/new": agent.reply(to: message, ["sessionId": "s1"])
            case "session/prompt":
                if let onPrompt { onPrompt(message, agent); return }
                let half = reply.index(reply.startIndex, offsetBy: reply.count / 2)
                agent.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(String(reply[..<half]))]])
                agent.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(String(reply[half...]))]])
                agent.reply(to: message, ["stopReason": "end_turn"])
            default: break
            }
        }
    }
}

/// Builds a harness whose transport is a fresh scripted agent per session.
func scriptedHarness(installed: Bool = true, stallTimeout: TimeInterval = 180, handshakeTimeout: TimeInterval = 2,
                     make: @escaping @Sendable () throws -> ScriptedAgent) -> ACPHarness {
    var definition = ACPAgentDefinition(id: "test", displayName: "Claude Code",
                                        locate: { installed ? AgentLaunchSpec(executable: URL(fileURLWithPath: "/fake/claude-agent-acp")) : nil },
                                        makeTransport: { _ in try make() })
    definition.stallTimeout = stallTimeout
    definition.handshakeTimeout = handshakeTimeout
    return ACPHarness(definition)
}

func temporaryDirectory(_ name: String = #function) -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func sampleTranscript() -> InsightsTranscript {
    InsightsTranscript(entries: [
        .init(id: "a/microphone/chunk-00000.wav", start: 0, end: 15, track: "microphone", speakerId: "M1", text: "Let's start with the Phone Link launch."),
        .init(id: "a/system/chunk-00000.wav", start: 15, end: 30, track: "system", speakerId: "S1", text: "QA needs another week on Samsung devices."),
        .init(id: "a/microphone/chunk-00001.wav", start: 30, end: 45, track: "microphone", speakerId: "M1", text: "Okay, we ship in v0.7.1 then. Arjun, fix the clipboard crash by Wednesday."),
        .init(id: "a/system/chunk-00001.wav", start: 45, end: 60, track: "system", speakerId: "S2", text: "On pricing, let's do 499 a month with a trial."),
    ], duration: 60)
}

let sampleReply = """
Here is the summary:
```json
{
  "language": {"primary": "en", "others": []},
  "overview": "Phone Link ships in v0.7.1. Arjun fixes the clipboard crash by Wednesday.",
  "keyQuote": {"text": "QA ko ek hafta aur chahiye", "speaker": "S1", "at": "00:20", "translation": "QA needs another week"},
  "speakers": [{"speakerId": "S1", "name": "Priya", "confidence": 0.8, "evidence": "addressed by name"}],
  "topics": [
    {"id": "t1", "title": "Phone Link launch", "summary": "QA needs a week; ship in v0.7.1.", "start": "00:00", "end": 44, "segmentIds": ["a/system/chunk-00000.wav", "bogus"],
     "sentiment": "tense", "energy": "high", "cues": [{"kind": "tension", "at": 20, "note": "pushback"}]},
    {"id": "t2", "title": "Pricing", "summary": "499 a month with a trial.", "start": 40, "end": 90, "segmentIds": ["a/system/chunk-00001.wav"], "recurringTopicId": "rt-old"}
  ],
  "decisions": [{"id": "d1", "text": "Ship Phone Link in v0.7.1", "topicId": "t1", "at": 31, "segmentIds": ["a/microphone/chunk-00001.wav"]}],
  "action_items": [{"id": "a1", "text": "Fix the clipboard crash", "owner": {"name": "Arjun"}, "due": "2026-12-10", "dueText": "by Wednesday",
                    "topicId": "t1", "at": "00:35", "segmentIds": ["a/microphone/chunk-00001.wav"], "suggestedPlatform": "Linear"}],
  "openQuestions": ["Annual discount?"],
  "parkingLot": [{"text": "Annual pricing", "topicId": "t2"}],
  "followUpEmails": [{"topicId": "t1", "to": ["Arjun"], "subject": "Phone Link", "body": "Hi"}, {"topicId": "zzz", "subject": "x", "body": "y"}],
  "carryOverResolutions": [{"itemRef": "old/a9", "status": "resolved", "evidence": "done"}]
}
```
"""
