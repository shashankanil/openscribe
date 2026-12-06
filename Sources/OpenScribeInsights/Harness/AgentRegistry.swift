import Foundation
import OpenScribeContext

/// The ACP agents OpenScribe can summarize with. Claude Code is the default. Any other agent that speaks
/// ACP over stdio (Codex's or Gemini CLI's ACP adapters, for example) can be used as a custom agent by
/// giving its command; nothing else in the pipeline changes.
public enum AgentRegistry {
    public static let claudeCodeID = "claude-code"
    public static let customID = "custom-acp"
    public static let defaultID = claudeCodeID

    public struct Entry: Equatable, Sendable {
        public var id: String
        public var displayName: String
        public var setupHint: String
    }

    public static let builtIn: [Entry] = [
        Entry(id: claudeCodeID, displayName: "Claude Code",
              setupHint: "npm install -g \(ClaudeCodeHarness.npmPackage), then run `claude` once to log in."),
        Entry(id: customID, displayName: "Custom ACP agent",
              setupHint: "Any agent that speaks the Agent Client Protocol over stdio."),
    ]

    /// A user-supplied ACP agent: a command (absolute path or a name found like other agents) and arguments.
    public struct CustomAgent: Equatable, Sendable {
        public var name: String
        public var command: String
        public var arguments: [String]
        public init(name: String, command: String, arguments: [String] = []) { self.name = name; self.command = command; self.arguments = arguments }
    }

    /// The harness for the chosen agent. Unknown ids, or a custom agent without a command, fall back to Claude Code.
    public static func harness(id: String, custom: CustomAgent? = nil, locator: AgentLocator = AgentLocator(),
                               managedBinDirectory: String? = nil) -> ACPHarness {
        if id == customID, let custom, let definition = customDefinition(custom, locator: locator) { return ACPHarness(definition) }
        return ClaudeCodeHarness.harness(locator: locator, managedBinDirectory: managedBinDirectory)
    }

    public static func customDefinition(_ custom: CustomAgent, locator: AgentLocator = AgentLocator()) -> ACPAgentDefinition? {
        let command = custom.command.trimmingCharacters(in: .whitespaces)
        guard !command.isEmpty else { return nil }
        let name = custom.name.trimmingCharacters(in: .whitespaces).isEmpty ? (command as NSString).lastPathComponent : custom.name
        return ACPAgentDefinition(id: customID, displayName: name, locate: {
            let found: AgentLaunchSpec?
            if command.hasPrefix("/") {
                let directory = (command as NSString).deletingLastPathComponent
                found = locator.nodeAgent((command as NSString).lastPathComponent, extra: [directory])
            } else {
                found = locator.nodeAgent(command)
            }
            guard var spec = found else { return nil }
            spec.arguments += custom.arguments
            return spec
        })
    }
}

extension HarnessAvailability {
    /// The agreed messages, naming whichever agent is in use ("Claude Code" by default).
    public func userMessage(agentName: String) -> String? {
        switch self {
        case .ready: return nil
        case .notInstalled: return "\(agentName) not detected. Install it to enable AI summaries."
        case .notSignedIn: return "\(agentName) isn't logged in. Log in to enable AI summaries."
        case .unreachable: return "Couldn't reach \(agentName). AI summary will retry."
        }
    }
}
