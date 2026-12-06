import Foundation
import OpenScribeContext

/// Finds an agent executable the way a Mac GUI app has to: apps launched from Finder get a minimal
/// PATH (/usr/bin:/bin:/usr/sbin:/sbin), so npm, nvm, Volta, Bun and Homebrew locations are searched too.
/// The file system is injected so every case is testable on any machine.
public struct AgentLocator: Sendable {
    public var home: URL
    public var environment: [String: String]
    public var fileExists: @Sendable (String) -> Bool
    public var isExecutable: @Sendable (String) -> Bool
    public var contentsOfDirectory: @Sendable (String) -> [String]
    public var readPrefix: @Sendable (String) -> String

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
                contentsOfDirectory: @escaping @Sendable (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] },
                readPrefix: @escaping @Sendable (String) -> String = { path in
                    guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
                    defer { try? handle.close() }
                    return String(decoding: handle.readData(ofLength: 128), as: UTF8.self)
                }) {
        self.home = home
        self.environment = environment
        self.fileExists = fileExists
        self.isExecutable = isExecutable
        self.contentsOfDirectory = contentsOfDirectory
        self.readPrefix = readPrefix
    }

    /// Candidate directories, most specific first. `extra` holds an OpenScribe-managed install, if any.
    public func searchDirectories(extra: [String] = []) -> [String] {
        let h = home.path
        var directories = extra
        directories += (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        directories += ["\(h)/.local/bin", "\(h)/.npm-global/bin", "\(h)/.volta/bin", "\(h)/.bun/bin", "\(h)/Library/pnpm",
                        "/opt/homebrew/bin", "/usr/local/bin"]
        // nvm keeps one bin folder per Node version; prefer the newest.
        let nvm = "\(h)/.nvm/versions/node"
        directories += contentsOfDirectory(nvm).sorted { Self.versionLess($1, $0) }.map { "\(nvm)/\($0)/bin" }
        directories += ["/usr/bin", "/bin"]
        var seen = Set<String>()
        return directories.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public func find(_ name: String, extra: [String] = []) -> String? {
        searchDirectories(extra: extra).map { "\($0)/\(name)" }.first { fileExists($0) && isExecutable($0) }
    }

    /// Launch spec for a Node-based agent such as `claude-agent-acp`. The script's `#!/usr/bin/env node`
    /// line needs `node` on PATH, so the child gets a PATH that includes it. nil when either is missing.
    public func nodeAgent(_ name: String, extra: [String] = []) -> AgentLaunchSpec? {
        guard let agent = find(name, extra: extra) else { return nil }
        let agentDirectory = (agent as NSString).deletingLastPathComponent
        var environment = self.environment
        let needsNode = readPrefix(agent).hasPrefix("#!") && readPrefix(agent).contains("node")
        var path = [agentDirectory]
        if needsNode {
            let node = isExecutable("\(agentDirectory)/node") ? "\(agentDirectory)/node" : find("node", extra: extra)
            guard let node else { return nil }
            path.append((node as NSString).deletingLastPathComponent)
        }
        path += ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        environment["PATH"] = path.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ":")
        return AgentLaunchSpec(executable: URL(fileURLWithPath: agent), environment: environment)
    }

    static func versionLess(_ a: String, _ b: String) -> Bool {
        let parse = { (s: String) in s.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").map { Int($0) ?? 0 } }
        return parse(a).lexicographicallyPrecedes(parse(b))
    }
}

/// Claude Code, driven only through its official ACP adapter (`@agentclientprotocol/claude-agent-acp`).
/// OpenScribe never runs the `claude` CLI itself or reads its terminal output.
public enum ClaudeCodeHarness {
    public static let agentExecutable = "claude-agent-acp"
    public static let npmPackage = "@agentclientprotocol/claude-agent-acp"

    /// Tools a summary session never needs. Sent as the adapter's session options, in addition to the
    /// permission policy, so a user's global "always allow" settings can't widen what a summary may do.
    public static let disallowedTools = ["Bash", "BashOutput", "KillShell", "Write", "Edit", "MultiEdit", "NotebookEdit",
                                         "WebFetch", "WebSearch", "Task"]

    public static func definition(locator: AgentLocator = AgentLocator(), managedBinDirectory: String? = nil,
                                  makeTransport: (@Sendable (AgentLaunchSpec) throws -> any ACPTransport)? = nil) -> ACPAgentDefinition {
        let extra = managedBinDirectory.map { [$0] } ?? []
        var definition = ACPAgentDefinition(
            id: "claude-code", displayName: "Claude Code",
            locate: { locator.nodeAgent(agentExecutable, extra: extra) },
            sessionMeta: ["claudeCode": ["options": ["disallowedTools": .array(disallowedTools.map { .string($0) })]]],
            // "default" is the adapter's ask-first mode, so every permission request reaches PermissionPolicy
            // instead of the adapter's own auto mode deciding.
            defaultPreferences: ["mode": "default"])
        if let makeTransport { definition.makeTransport = makeTransport }
        return definition
    }

    public static func harness(locator: AgentLocator = AgentLocator(), managedBinDirectory: String? = nil) -> ACPHarness {
        ACPHarness(definition(locator: locator, managedBinDirectory: managedBinDirectory))
    }
}
