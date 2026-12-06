import Foundation
import OpenScribeInsights

/// Settings for Claude Code summaries and everything built on them. Every field decodes leniently so
/// older settings files keep working. Credentials are never stored here; they live in CredentialStore
/// under `TicketCredentialAccount.account(_:)`.
struct MeetingIntelligenceSettings: Codable, Equatable {
    /// Summarize finished meetings with an ACP agent (Claude Code by default). The existing
    /// language-model summary still runs.
    var claudeSummaries = true
    /// Which ACP agent writes the summaries: `AgentRegistry.claudeCodeID` or `AgentRegistry.customID`.
    var agentID = AgentRegistry.defaultID
    /// Values from the agent's own Model / Effort options ("default" leaves the agent's choice), e.g. "haiku".
    var agentModel = "default"
    var agentEffort = "default"
    /// A custom ACP agent: display name, command (path or name) and arguments.
    var customAgentName = ""
    var customAgentCommand = ""
    var customAgentArguments: [String] = []
    /// BCP-47 code of the language summaries are written in, whatever languages were spoken.
    var summaryLanguage = "en"
    /// Remove sensitive values before anything is sent to Claude Code.
    var redactBeforeAI = true
    var redactionTerms: [String] = []
    /// Keep voiceprints of named people on this Mac so later meetings name them automatically.
    var rememberVoices = true
    /// Show a reminder (with copyable text) to tell people they're being recorded.
    var recordingNotice = true
    /// Minutes before a calendar meeting to prepare the brief. 0 turns it off.
    var briefLeadMinutes = 10

    /// Obsidian vault folder for the decisions log. Empty: not configured.
    var obsidianVaultPath = ""
    var obsidianFolder = "Decisions"
    var obsidianEnabled = false

    /// Non-secret connector details. API keys/tokens are in CredentialStore.
    var linearDefaultTeamID = ""
    var jiraSite = ""
    var jiraEmail = ""
    var jiraDefaultProject = ""

    init() {}

    private enum CodingKeys: String, CodingKey {
        case claudeSummaries, agentID, agentModel, agentEffort, customAgentName, customAgentCommand, customAgentArguments, summaryLanguage, redactBeforeAI, redactionTerms, rememberVoices, recordingNotice, briefLeadMinutes
        case obsidianVaultPath, obsidianFolder, obsidianEnabled, linearDefaultTeamID, jiraSite, jiraEmail, jiraDefaultProject
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MeetingIntelligenceSettings()
        claudeSummaries = (try? c.decodeIfPresent(Bool.self, forKey: .claudeSummaries)) ?? d.claudeSummaries
        agentID = (try? c.decodeIfPresent(String.self, forKey: .agentID)) ?? d.agentID
        agentModel = (try? c.decodeIfPresent(String.self, forKey: .agentModel)) ?? d.agentModel
        agentEffort = (try? c.decodeIfPresent(String.self, forKey: .agentEffort)) ?? d.agentEffort
        customAgentName = (try? c.decodeIfPresent(String.self, forKey: .customAgentName)) ?? d.customAgentName
        customAgentCommand = (try? c.decodeIfPresent(String.self, forKey: .customAgentCommand)) ?? d.customAgentCommand
        customAgentArguments = (try? c.decodeIfPresent([String].self, forKey: .customAgentArguments)) ?? d.customAgentArguments
        summaryLanguage = (try? c.decodeIfPresent(String.self, forKey: .summaryLanguage)) ?? d.summaryLanguage
        redactBeforeAI = (try? c.decodeIfPresent(Bool.self, forKey: .redactBeforeAI)) ?? d.redactBeforeAI
        redactionTerms = (try? c.decodeIfPresent([String].self, forKey: .redactionTerms)) ?? d.redactionTerms
        rememberVoices = (try? c.decodeIfPresent(Bool.self, forKey: .rememberVoices)) ?? d.rememberVoices
        recordingNotice = (try? c.decodeIfPresent(Bool.self, forKey: .recordingNotice)) ?? d.recordingNotice
        briefLeadMinutes = (try? c.decodeIfPresent(Int.self, forKey: .briefLeadMinutes)) ?? d.briefLeadMinutes
        obsidianVaultPath = (try? c.decodeIfPresent(String.self, forKey: .obsidianVaultPath)) ?? d.obsidianVaultPath
        obsidianFolder = (try? c.decodeIfPresent(String.self, forKey: .obsidianFolder)) ?? d.obsidianFolder
        obsidianEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .obsidianEnabled)) ?? d.obsidianEnabled
        linearDefaultTeamID = (try? c.decodeIfPresent(String.self, forKey: .linearDefaultTeamID)) ?? d.linearDefaultTeamID
        jiraSite = (try? c.decodeIfPresent(String.self, forKey: .jiraSite)) ?? d.jiraSite
        jiraEmail = (try? c.decodeIfPresent(String.self, forKey: .jiraEmail)) ?? d.jiraEmail
        jiraDefaultProject = (try? c.decodeIfPresent(String.self, forKey: .jiraDefaultProject)) ?? d.jiraDefaultProject
    }

    var customAgent: AgentRegistry.CustomAgent? {
        agentID == AgentRegistry.customID && !customAgentCommand.isEmpty
            ? AgentRegistry.CustomAgent(name: customAgentName, command: customAgentCommand, arguments: customAgentArguments) : nil
    }

    /// Identifies the harness configuration, so a change in Settings swaps the agent.
    var agentKey: String { [agentID, customAgentCommand, customAgentArguments.joined(separator: " ")].joined(separator: "|") }

    /// Session config choices sent over ACP. "default" means: leave it to the agent.
    var agentPreferences: [String: String] {
        var preferences: [String: String] = [:]
        if agentModel != "default", !agentModel.isEmpty { preferences["model"] = agentModel }
        if agentEffort != "default", !agentEffort.isEmpty { preferences["thought_level"] = agentEffort }
        return preferences
    }

    var redactor: Redactor? { redactBeforeAI ? Redactor(customTerms: redactionTerms) : nil }

    var decisionStore: (any DecisionStore)? {
        guard obsidianEnabled, !obsidianVaultPath.isEmpty else { return nil }
        return ObsidianDecisionStore(vault: URL(fileURLWithPath: (obsidianVaultPath as NSString).expandingTildeInPath, isDirectory: true),
                                     folder: obsidianFolder)
    }

    /// The text people can paste into the meeting chat. Shown by the recording reminder panel (not built yet).
    static let recordingNoticeText = "Heads up: I'm recording this call with OpenScribe for notes. Tell me if you'd rather I didn't."
}
