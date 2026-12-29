import Foundation
import OpenScribeContext

/// Whether an agent harness can run a summary right now. The three unavailable cases are distinct
/// because each needs a different fix from the user.
public enum HarnessAvailability: Equatable, Sendable {
    case ready
    /// The agent binary (or the runtime it needs, such as Node.js) is not on this Mac.
    case notInstalled
    /// The agent starts but reports that it is not authenticated.
    case notSignedIn
    /// Installed and signed in, but the connection could not start, timed out or dropped.
    case unreachable(detail: String)

    public var isReady: Bool { self == .ready }

    /// Whether automatic backoff retries make sense. Installing or signing in needs the user,
    /// so those cases are re-checked when the app becomes active instead.
    public var retriesAutomatically: Bool { if case .unreachable = self { return true }; return false }
}

/// One content block in an ACP prompt (`ContentBlock` in the ACP schema).
public enum ACPContentBlock: Equatable, Sendable {
    case text(String)
    /// A file the agent can open itself with its own tools or through `fs/read_text_file`.
    case resourceLink(uri: String, name: String, mimeType: String?)
    /// Embedded text content; requires the agent's `embeddedContext` prompt capability.
    case resource(uri: String, text: String, mimeType: String?)

    public var json: JSONValue {
        switch self {
        case .text(let text): return ["type": "text", "text": .string(text)]
        case .resourceLink(let uri, let name, let mimeType):
            var object: [String: JSONValue] = ["type": "resource_link", "uri": .string(uri), "name": .string(name)]
            if let mimeType { object["mimeType"] = .string(mimeType) }
            return .object(object)
        case .resource(let uri, let text, let mimeType):
            var resource: [String: JSONValue] = ["uri": .string(uri), "text": .string(text)]
            if let mimeType { resource["mimeType"] = .string(mimeType) }
            return ["type": "resource", "resource": .object(resource)]
        }
    }

    public static func file(_ url: URL, mimeType: String? = nil) -> ACPContentBlock {
        .resourceLink(uri: url.absoluteString, name: url.lastPathComponent, mimeType: mimeType)
    }
}

/// What a running prompt reports, reduced from ACP `session/update` notifications.
public enum HarnessEvent: Equatable, Sendable {
    case text(String)
    case thought(String)
    case toolCall(id: String, title: String, status: String)
    case finished(stopReason: String)
}

/// An MCP server the agent should connect to for this session (ACP `McpServer`, stdio variant).
public struct MCPServerSpec: Equatable, Sendable {
    public var name: String
    public var command: String
    public var arguments: [String]
    public var environment: [String: String]

    public init(name: String, command: String, arguments: [String] = [], environment: [String: String] = [:]) {
        self.name = name
        self.command = command
        self.arguments = arguments
        self.environment = environment
    }

    var json: JSONValue {
        ["name": .string(name), "command": .string(command), "args": .array(arguments.map { .string($0) }),
         "env": .array(environment.sorted { $0.key < $1.key }.map { ["name": .string($0.key), "value": .string($0.value)] })]
    }
}

public struct HarnessSessionConfig: Sendable {
    public var workspace: URL
    public var mcpServers: [MCPServerSpec]
    public var policy: PermissionPolicy
    /// Agent-specific session options (ACP `_meta`), e.g. the tools a Claude Code session may not use.
    public var meta: JSONValue?
    /// Wanted values for the agent's session config options, keyed by option id or ACP category
    /// (e.g. `"model": "haiku"`, `"thought_level": "low"`). Values the agent doesn't offer are skipped.
    public var preferences: [String: String]

    public init(workspace: URL, mcpServers: [MCPServerSpec] = [], policy: PermissionPolicy, meta: JSONValue? = nil,
                preferences: [String: String] = [:]) {
        self.workspace = workspace
        self.mcpServers = mcpServers
        self.policy = policy
        self.meta = meta
        self.preferences = preferences
    }
}

/// One ACP session config option (`SessionConfigOption`): a select such as Model or Effort that the agent
/// reports on `session/new` and the client changes with `session/set_config_option`. Agent-neutral, so
/// the model list in Settings is whatever the chosen agent offers.
public struct AgentConfigOption: Codable, Equatable, Sendable, Identifiable {
    public struct Choice: Codable, Equatable, Sendable {
        public var value: String
        public var name: String
        public var description: String?
        public init(value: String, name: String, description: String? = nil) { self.value = value; self.name = name; self.description = description }
    }
    public var id: String
    public var name: String
    /// ACP category: "model", "thought_level", "mode", "speed", … (nil when the agent gives none).
    public var category: String?
    public var currentValue: String?
    public var choices: [Choice]

    public init(id: String, name: String, category: String? = nil, currentValue: String? = nil, choices: [Choice] = []) {
        self.id = id; self.name = name; self.category = category; self.currentValue = currentValue; self.choices = choices
    }

    /// Reads `configOptions` from a `session/new` or `session/set_config_option` result. Only selects are kept.
    public static func parse(_ value: JSONValue?) -> [AgentConfigOption] {
        guard case .array(let items)? = value else { return [] }
        return items.compactMap { item in
            guard let id = item["id"]?.stringValue, (item["type"]?.stringValue ?? "select") == "select" else { return nil }
            var choices: [Choice] = []
            if case .array(let options)? = item["options"] {
                for option in options {
                    if let value = option["value"]?.stringValue {
                        choices.append(Choice(value: value, name: option["name"]?.stringValue ?? value, description: option["description"]?.stringValue))
                    } else if case .array(let grouped)? = option["options"] { // grouped selects
                        for inner in grouped {
                            if let value = inner["value"]?.stringValue {
                                choices.append(Choice(value: value, name: inner["name"]?.stringValue ?? value, description: inner["description"]?.stringValue))
                            }
                        }
                    }
                }
            }
            return AgentConfigOption(id: id, name: item["name"]?.stringValue ?? id, category: item["category"]?.stringValue,
                                     currentValue: item["currentValue"]?.stringValue, choices: choices)
        }
    }

    /// The `set_config_option` calls needed to apply `preferences` (keyed by id or category), skipping
    /// values already current and values the agent doesn't offer.
    public static func changes(for preferences: [String: String], in options: [AgentConfigOption]) -> [(configId: String, value: String)] {
        options.compactMap { option in
            guard let wanted = preferences[option.id] ?? option.category.flatMap({ preferences[$0] }),
                  !wanted.isEmpty, wanted != option.currentValue, option.choices.contains(where: { $0.value == wanted }) else { return nil }
            return (option.id, wanted)
        }
    }

    public static func model(in options: [AgentConfigOption]) -> AgentConfigOption? { options.first { $0.category == "model" || $0.id == "model" } }
    public static func effort(in options: [AgentConfigOption]) -> AgentConfigOption? { options.first { $0.category == "thought_level" || $0.id == "effort" } }
}

/// A probe's result plus the options the agent reported, so Settings can list real models.
public struct HarnessProbe: Equatable, Sendable {
    public var availability: HarnessAvailability
    public var options: [AgentConfigOption]
    public init(availability: HarnessAvailability, options: [AgentConfigOption] = []) { self.availability = availability; self.options = options }
}

/// A coding-agent harness OpenScribe can drive. Claude Code is the first adapter; Codex, Gemini CLI
/// and others are added as new conformances without changing the summary pipeline.
public protocol Harness: Sendable {
    var id: String { get }
    var displayName: String { get }
    /// Classifies availability without running a prompt.
    func probe() async -> HarnessAvailability
    func startSession(_ config: HarnessSessionConfig) async throws -> any HarnessSession
    /// Maps a failure (before or during a session) onto one of the availability cases.
    func classify(_ error: Error) async -> HarnessAvailability
    /// Like `probe`, also returning the session config options (models, effort) the agent offers.
    func probeDetails() async -> HarnessProbe
}

public extension Harness {
    func probeDetails() async -> HarnessProbe { HarnessProbe(availability: await probe()) }
}

public protocol HarnessSession: Sendable {
    /// Sends one prompt turn and streams its updates; the stream ends after `.finished`.
    func prompt(_ blocks: [ACPContentBlock]) -> AsyncThrowingStream<HarnessEvent, Error>
    func cancel() async
    func close() async
    /// Session config options after preferences were applied (empty if the agent reports none).
    var configOptions: [AgentConfigOption] { get }
}

public extension HarnessSession {
    var configOptions: [AgentConfigOption] { [] }
}

public extension HarnessSession {
    /// Runs one turn and returns the agent's complete reply text.
    func complete(_ blocks: [ACPContentBlock], onEvent: (@Sendable (HarnessEvent) -> Void)? = nil) async throws -> (text: String, stopReason: String) {
        var text = ""
        var stop = "end_turn"
        for try await event in prompt(blocks) {
            onEvent?(event)
            switch event {
            case .text(let chunk): text += chunk
            case .finished(let reason): stop = reason
            default: break
            }
        }
        return (text, stop)
    }
}

/// Fixed answers to an agent's permission requests. Summaries only need to read the meeting workspace
/// and call OpenScribe's own tools; shell, network and writes are always refused, so no dialog is needed.
public struct PermissionPolicy: Sendable, Equatable {
    public var readableRoots: [URL]
    /// Tool name prefixes that are always allowed (OpenScribe's own MCP tools). Each ends in `__`, so a
    /// server whose name merely starts the same doesn't match.
    public var allowedToolPrefixes: [String]

    public init(readableRoots: [URL], allowedToolPrefixes: [String] = ["mcp__\(EvidenceServer.serverName)__"]) {
        self.readableRoots = readableRoots.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        self.allowedToolPrefixes = allowedToolPrefixes
    }

    public func canRead(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        return readableRoots.contains { url.path == $0.path || url.path.hasPrefix($0.path + "/") }
    }

    /// The tool a `tool_call`, `tool_call_update` or permission request is for. Claude Code's adapter puts it in
    /// `name` since 0.71.0 and in `_meta` before that.
    static func toolName(_ toolCall: JSONValue?) -> String? {
        toolCall?["name"]?.stringValue ?? toolCall?["_meta"]?["claudeCode"]?["toolName"]?.stringValue
    }

    /// Answers `session/request_permission` with an ACP `RequestPermissionOutcome`.
    /// - Parameter announcedTool: the name the agent gave when it announced this call, for agents that leave it
    ///   out of the request (Claude Code's adapter before 0.71.0).
    public func decide(_ params: JSONValue?, announcedTool: String? = nil) -> JSONValue {
        let toolCall = params?["toolCall"]
        let options = params?["options"]?.arrayValue ?? []
        let kind = toolCall?["kind"]?.stringValue ?? "other"
        let paths = (toolCall?["locations"]?.arrayValue ?? []).compactMap { $0["path"]?.stringValue }
        // The title is never used: it can be a shell command or anything else the model wrote. `rawInput` is the
        // tool's own arguments, so its `server` only counts when nothing names the tool.
        let ownTool: Bool
        if let tool = Self.toolName(toolCall) ?? announcedTool {
            ownTool = allowedToolPrefixes.contains { tool.hasPrefix($0) }
        } else if let server = toolCall?["rawInput"]?["server"]?.stringValue {
            ownTool = allowedToolPrefixes.contains("mcp__\(server)__")
        } else {
            ownTool = false
        }
        let safeRead = ["read", "search", "think"].contains(kind) && !paths.isEmpty && paths.allSatisfy(canRead)
        let allow = ownTool || safeRead
        if !allow, Self.toolName(toolCall) == nil, announcedTool == nil {
            NSLog("OpenScribe refused an agent's tool call that came without a tool name (kind: %@)", kind)
        }
        let wanted = allow ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"]
        for kind in wanted {
            if let option = options.first(where: { $0["kind"]?.stringValue == kind }), let id = option["optionId"]?.stringValue {
                return ["outcome": ["outcome": "selected", "optionId": .string(id)]]
            }
        }
        return ["outcome": ["outcome": "cancelled"]]
    }
}
