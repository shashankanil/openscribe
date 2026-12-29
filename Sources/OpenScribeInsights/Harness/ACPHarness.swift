import Foundation
import OpenScribeContext

public enum HarnessError: Error, Equatable, Sendable {
    case notInstalled
    /// The agent's `auth/status` says nobody is signed in.
    case notSignedIn
    case protocolMismatch(Int)
    case stalled(seconds: Int)
}

/// Everything that distinguishes one ACP agent from another. Adding a harness (Codex, Gemini CLI)
/// means writing one of these, not a new protocol stack.
public struct ACPAgentDefinition: Sendable {
    public var id: String
    public var displayName: String
    public var locate: @Sendable () -> AgentLaunchSpec?
    public var makeTransport: @Sendable (AgentLaunchSpec) throws -> any ACPTransport
    /// Agent-specific `_meta` sent with `session/new`.
    public var sessionMeta: JSONValue?
    public var handshakeTimeout: TimeInterval = 20
    /// No update at all for this long means the session is stuck. Agents can think for minutes without sending one.
    public var stallTimeout: TimeInterval = 10 * 60
    /// Upper bound for one prompt turn, however busy the agent looks.
    public var turnTimeout: TimeInterval = 20 * 60

    /// Session config values every session gets unless the caller overrides them (e.g. Claude Code's
    /// permission mode, so OpenScribe's `PermissionPolicy` answers every request).
    public var defaultPreferences: [String: String]

    public init(id: String, displayName: String, locate: @escaping @Sendable () -> AgentLaunchSpec?,
                makeTransport: @escaping @Sendable (AgentLaunchSpec) throws -> any ACPTransport = { try ProcessTransport($0) },
                sessionMeta: JSONValue? = nil, defaultPreferences: [String: String] = [:]) {
        self.id = id
        self.displayName = displayName
        self.locate = locate
        self.makeTransport = makeTransport
        self.sessionMeta = sessionMeta
        self.defaultPreferences = defaultPreferences
    }
}

/// A `Harness` for any agent that speaks the Agent Client Protocol over stdio.
/// Lifecycle (initialize → session/new → session/prompt ⇄ session/update → session/cancel) follows
/// T3 Code's ACP session runtime (pingdotgg/t3code, packages/provider-acp). See docs/MEETING-INTELLIGENCE.md.
public final class ACPHarness: Harness, @unchecked Sendable {
    public static let protocolVersion = 1
    public let definition: ACPAgentDefinition
    public var id: String { definition.id }
    public var displayName: String { definition.displayName }

    public init(_ definition: ACPAgentDefinition) { self.definition = definition }

    public func probe() async -> HarnessAvailability { await probeDetails().availability }

    public func probeDetails() async -> HarnessProbe {
        let probeDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-probe-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: probeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: probeDirectory) }
        do {
            // session/new is where agents enforce authentication, so a probe opens (and drops) a session.
            let session = try await startSession(HarnessSessionConfig(workspace: probeDirectory, policy: PermissionPolicy(readableRoots: [probeDirectory])))
            let options = session.configOptions
            await session.close()
            return HarnessProbe(availability: .ready, options: options)
        } catch {
            return HarnessProbe(availability: await classify(error))
        }
    }

    public func classify(_ error: Error) async -> HarnessAvailability {
        Self.classify(error)
    }

    /// Pure mapping from a failure to an availability case; unit-tested for each case.
    public static func classify(_ error: Error) -> HarnessAvailability {
        switch error {
        case HarnessError.notInstalled: return .notInstalled
        case HarnessError.notSignedIn: return .notSignedIn
        case ACPError.launchFailed: return .notInstalled
        case let acp as ACPError where acp.isAuthenticationRequired: return .notSignedIn
        case ACPError.closed(let code, let stderr):
            let text = stderr.lowercased()
            // 127: the shell could not find the program, e.g. `env: node: No such file or directory`.
            if code == 127 || text.contains("no such file or directory") && text.contains("node") { return .notInstalled }
            if ["not logged in", "please log in", "/login", "authentication required", "invalid api key", "oauth token"].contains(where: text.contains) {
                return .notSignedIn
            }
            return .unreachable(detail: code.map { "Claude Code stopped (exit \($0))." } ?? "The connection closed.")
        case ACPError.timeout(let method): return .unreachable(detail: "No reply to \(method).")
        case HarnessError.stalled(let seconds): return .unreachable(detail: "No progress for \(seconds) seconds.")
        case HarnessError.protocolMismatch(let version): return .unreachable(detail: "Unsupported protocol version \(version).")
        case ACPError.rpc(_, let message, _): return .unreachable(detail: message)
        default: return .unreachable(detail: error.localizedDescription)
        }
    }

    public func startSession(_ config: HarnessSessionConfig) async throws -> any HarnessSession {
        guard let spec = definition.locate() else { throw HarnessError.notInstalled }
        let transport = try definition.makeTransport(spec)
        let connection = ACPConnection(transport: transport)
        let router = UpdateRouter()
        let policy = config.policy
        await connection.start(notifications: { method, params in
            if method == "session/update" { router.deliver(params) }
        }, requests: { method, params in
            router.touch()
            switch method {
            case "session/request_permission":
                return policy.decide(params, announcedTool: router.toolName(for: params?["toolCall"]?["toolCallId"]?.stringValue))
            case "fs/read_text_file": return try Self.readTextFile(params, policy: policy)
            default: throw ACPError.rpc(code: -32601, message: "Method not found: \(method)", data: nil)
            }
        })
        do {
            let initialized = try await connection.request("initialize", params: [
                "protocolVersion": .int(Self.protocolVersion),
                "clientCapabilities": ["fs": ["readTextFile": true, "writeTextFile": false], "terminal": false],
                "clientInfo": ["name": "OpenScribe", "version": "1"],
            ], timeout: definition.handshakeTimeout)
            if let version = initialized["protocolVersion"]?.intValue, version != Self.protocolVersion {
                throw HarnessError.protocolMismatch(version)
            }
            // Some agents (claude-agent-acp among them) open sessions without a login and only fail at the
            // first prompt. When the agent advertises ACP's `auth/status`, ask it first. Any failure here is
            // ignored: the method is still marked unstable in the spec, and session/new remains the gate.
            if initialized["agentCapabilities"]?["auth"]?["status"] != nil,
               let status = try? await connection.request("auth/status", params: .object([:]), timeout: min(10, definition.handshakeTimeout)),
               status["state"]?.stringValue == "unauthenticated" {
                throw HarnessError.notSignedIn
            }
            var params: [String: JSONValue] = [
                "cwd": .string(config.workspace.standardizedFileURL.path),
                "mcpServers": .array(config.mcpServers.map(\.json)),
            ]
            if let meta = config.meta ?? definition.sessionMeta { params["_meta"] = meta }
            let created = try await connection.request("session/new", params: .object(params), timeout: definition.handshakeTimeout)
            guard let sessionID = created["sessionId"]?.stringValue else { throw ACPError.malformed("session/new returned no sessionId") }
            // Model, effort and similar choices go through ACP session config options. A value the agent
            // doesn't offer is skipped, and a refused change leaves the agent's default: neither is worth
            // failing a summary over.
            var options = AgentConfigOption.parse(created["configOptions"])
            let preferences = definition.defaultPreferences.merging(config.preferences) { _, chosen in chosen }
            for change in AgentConfigOption.changes(for: preferences, in: options) {
                if let result = try? await connection.request("session/set_config_option", params: [
                    "sessionId": .string(sessionID), "configId": .string(change.configId), "value": .string(change.value),
                ], timeout: definition.handshakeTimeout) {
                    let updated = AgentConfigOption.parse(result["configOptions"])
                    if !updated.isEmpty { options = updated }
                    else if let index = options.firstIndex(where: { $0.id == change.configId }) { options[index].currentValue = change.value }
                }
            }
            return ACPSession(id: sessionID, connection: connection, router: router, definition: definition, configOptions: options)
        } catch {
            await connection.shutdown()
            throw error
        }
    }

    static func readTextFile(_ params: JSONValue?, policy: PermissionPolicy) throws -> JSONValue {
        guard let path = params?["path"]?.stringValue, policy.canRead(path) else {
            throw ACPError.rpc(code: -32602, message: "OpenScribe only shares files in this meeting's workspace.", data: nil)
        }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        guard params?["line"]?.intValue != nil || params?["limit"]?.intValue != nil else { return ["content": .string(text)] }
        let lines = text.components(separatedBy: "\n")
        let start = max(0, (params?["line"]?.intValue ?? 1) - 1)
        let count = params?["limit"]?.intValue ?? lines.count
        let slice = start < lines.count ? lines[start..<min(lines.count, start + max(0, count))] : []
        return ["content": .string(slice.joined(separator: "\n"))]
    }
}

/// Routes `session/update` notifications to the prompt that is currently streaming.
final class UpdateRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<HarnessEvent, Error>.Continuation?
    private(set) var lastActivity = Date()
    /// Tool names by call id, for agents that name a tool when announcing it but not when asking permission.
    private var toolNames: [String: String] = [:]

    func attach(_ continuation: AsyncThrowingStream<HarnessEvent, Error>.Continuation?) {
        lock.lock(); defer { lock.unlock() }
        self.continuation = continuation
        lastActivity = Date()
    }

    func touch() { lock.lock(); lastActivity = Date(); lock.unlock() }

    var idleSeconds: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastActivity) }

    func toolName(for callID: String?) -> String? { lock.lock(); defer { lock.unlock() }; return callID.flatMap { toolNames[$0] } }

    func deliver(_ params: JSONValue?) {
        let update = params?["update"]
        lock.lock()
        lastActivity = Date()
        if let id = update?["toolCallId"]?.stringValue, let name = PermissionPolicy.toolName(update) { toolNames[id] = name }
        let continuation = self.continuation
        lock.unlock()
        guard let continuation, let event = Self.event(update) else { return }
        continuation.yield(event)
    }

    static func event(_ update: JSONValue?) -> HarnessEvent? {
        guard let kind = update?["sessionUpdate"]?.stringValue else { return nil }
        switch kind {
        case "agent_message_chunk":
            return update?["content"]?["text"]?.stringValue.map(HarnessEvent.text)
        case "agent_thought_chunk":
            return update?["content"]?["text"]?.stringValue.map(HarnessEvent.thought)
        case "tool_call", "tool_call_update":
            return .toolCall(id: update?["toolCallId"]?.stringValue ?? "", title: update?["title"]?.stringValue ?? "",
                             status: update?["status"]?.stringValue ?? "pending")
        default: return nil
        }
    }
}

final class ACPSession: HarnessSession, @unchecked Sendable {
    let id: String
    private let connection: ACPConnection
    private let router: UpdateRouter
    private let definition: ACPAgentDefinition
    let configOptions: [AgentConfigOption]

    init(id: String, connection: ACPConnection, router: UpdateRouter, definition: ACPAgentDefinition, configOptions: [AgentConfigOption] = []) {
        self.id = id
        self.connection = connection
        self.router = router
        self.definition = definition
        self.configOptions = configOptions
    }

    func prompt(_ blocks: [ACPContentBlock]) -> AsyncThrowingStream<HarnessEvent, Error> {
        AsyncThrowingStream { continuation in
            router.attach(continuation)
            let params: JSONValue = ["sessionId": .string(id), "prompt": .array(blocks.map(\.json))]
            let turn = Task { [connection, definition, router] in
                do {
                    let result = try await connection.request("session/prompt", params: params, timeout: definition.turnTimeout)
                    router.attach(nil)
                    continuation.yield(.finished(stopReason: result["stopReason"]?.stringValue ?? "end_turn"))
                    continuation.finish()
                } catch {
                    router.attach(nil)
                    continuation.finish(throwing: error)
                }
            }
            let stall = definition.stallTimeout
            let watchdog = Task { [router] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if router.idleSeconds > stall {
                        turn.cancel()
                        continuation.finish(throwing: HarnessError.stalled(seconds: Int(stall)))
                        return
                    }
                }
            }
            continuation.onTermination = { _ in watchdog.cancel(); turn.cancel() }
        }
    }

    func cancel() async {
        try? await connection.notify("session/cancel", params: ["sessionId": .string(id)])
    }

    func close() async {
        await connection.shutdown()
    }
}
