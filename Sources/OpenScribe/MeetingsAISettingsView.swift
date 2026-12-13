import AppKit
import OpenScribeInsights
import SwiftUI

/// Settings → Meetings & AI (mockup v2, screen 4): the ACP agent and its model, what is redacted before
/// anything leaves the Mac, ticket connectors by API key, and the decision log.
struct MeetingsAISettingsView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var intelligence: MeetingIntelligence

    @State private var showCustomAgent = false
    @State private var newTerm = ""
    @State private var confirmForgetVoices = false

    private var config: MeetingIntelligenceSettings { controller.settings.intelligence }

    private func binding<T>(_ keyPath: WritableKeyPath<MeetingIntelligenceSettings, T>) -> Binding<T> {
        Binding(get: { controller.settings.intelligence[keyPath: keyPath] },
                set: { value in _ = controller.updateSettings { $0.intelligence[keyPath: keyPath] = value } })
    }

    private func update(_ change: (inout MeetingIntelligenceSettings) -> Void) {
        _ = controller.updateSettings { change(&$0.intelligence) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowLayout.settingsSpacing) {
                agentGroup.id(SettingsTopic.agent)
                SettingsDetails(topic: .privacy, symbol: "eye.slash", summary: privacySummary) { privacyGroup }
                SettingsDetails(topic: .tickets, symbol: "checklist", summary: "Linear, Jira and Plain") { connectorsGroup }
                SettingsDetails(topic: .decisions, symbol: "doc.text", summary: intelligence.decisionLogName ?? "Choose an Obsidian vault") { decisionLogGroup }
            }
            .flowPageBody()
        }
        .onAppear { intelligence.refreshAgent() }
    }

    // MARK: - AI agent

    private var agentGroup: some View {
        FlowSettingsGroup(title: "AI agent") {
            FlowSettingsRow(title: "Summarize meetings with an AI agent", detail: "Runs through your own login. Nothing is shared with OpenScribe’s servers.", symbol: "sparkles") {
                Toggle("", isOn: binding(\.claudeSummaries)).labelsHidden().toggleStyle(.switch)
            }
            FlowRowDivider()
            FlowSettingsRow(title: "Agent", detail: "Any agent that speaks the Agent Client Protocol (ACP).", symbol: "cpu") {
                Picker("", selection: Binding(get: { config.agentID }, set: { id in
                    update { $0.agentID = id; $0.agentModel = "default"; $0.agentEffort = "default" }
                    showCustomAgent = id == AgentRegistry.customID
                    intelligence.refreshAgent()
                })) {
                    ForEach(AgentRegistry.builtIn, id: \.id) { entry in
                        Text(entry.id == AgentRegistry.defaultID ? "\(entry.displayName) (default)" : entry.displayName).tag(entry.id)
                    }
                }
                .labelsHidden().fixedSize()
            }
            statusStrip
            if config.agentID == AgentRegistry.customID || showCustomAgent { customAgentFields }
            FlowRowDivider()
            FlowSettingsRow(title: "Model", detail: modelDetail, symbol: "square.stack.3d.up") {
                modelPicker
            }
            FlowRowDivider()
            FlowSettingsRow(title: "Effort", detail: "How long the agent thinks before answering. Lower is faster.", symbol: "gauge.with.dots.needle.33percent") {
                effortPicker
            }
        }
    }

    private var statusStrip: some View {
        VStack(alignment: .leading, spacing: 0) {
            statusLine
            setupFailure
        }
    }

    private var statusLine: some View {
        HStack(spacing: 7) {
            switch intelligence.availability {
            case .ready?:
                Circle().fill(FlowTheme.success).frame(width: 7, height: 7)
                Text("Ready · signed in").font(.system(size: 12, weight: .semibold)).foregroundStyle(FlowTheme.success)
            case .notInstalled?:
                Circle().fill(FlowTheme.warning).frame(width: 7, height: 7)
                Text(intelligence.message(for: .notInstalled) ?? "").font(.system(size: 12, weight: .medium)).foregroundStyle(FlowTheme.warning)
            case .notSignedIn?:
                Circle().fill(FlowTheme.warning).frame(width: 7, height: 7)
                Text(intelligence.message(for: .notSignedIn) ?? "").font(.system(size: 12, weight: .medium)).foregroundStyle(FlowTheme.warning)
            case .unreachable(let detail)?:
                Circle().fill(FlowTheme.recording).frame(width: 7, height: 7)
                Text(intelligence.message(for: .unreachable(detail: detail)) ?? "").font(.system(size: 12, weight: .medium)).foregroundStyle(FlowTheme.recording)
                    .help(detail)
            case nil:
                ProgressView().controlSize(.small)
                Text("Checking \(intelligence.agentName)…").font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
            }
            Spacer()
            if intelligence.canInstallAgent {
                if intelligence.agentSetup == .installing {
                    ProgressView().controlSize(.small)
                    Text("Setting up…").font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
                } else {
                    Button("Set up") { intelligence.installAgent() }.buttonStyle(.flow(.primary, size: .small))
                }
            }
            Button("Check again") { intelligence.refreshAgent() }.buttonStyle(.flow(.ghost, size: .small))
                .disabled(intelligence.agentSetup == .installing)
        }
        .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 4)
        .frame(minHeight: 32)
        .background(FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.leading, FlowLayout.rowTextInset).padding(.trailing, 14).padding(.bottom, 11)
    }

    @ViewBuilder private var setupFailure: some View {
        if case .failed(let message) = intelligence.agentSetup, intelligence.canInstallAgent {
            HStack(alignment: .top, spacing: 8) {
                Text(message).font(.system(size: 11.5)).foregroundStyle(FlowTheme.warning).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("How to install") { NSWorkspace.shared.open(MeetingIntelligence.installHelpURL) }.buttonStyle(.flow(.ghost, size: .small))
            }
            .padding(.leading, FlowLayout.rowTextInset).padding(.trailing, 14).padding(.bottom, 11)
        }
    }

    private var customAgentFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("Name", text: binding(\.customAgentName)).flowField().frame(width: 160)
                TextField("Command, e.g. my-agent", text: binding(\.customAgentCommand)).flowField()
                    .font(.system(size: 12.5, design: .monospaced))
            }
            TextField("Arguments, e.g. --acp", text: Binding(get: { config.customAgentArguments.joined(separator: " ") },
                                                              set: { value in update { $0.customAgentArguments = value.split(separator: " ").map(String.init) } }))
                .flowField().font(.system(size: 12.5, design: .monospaced))
            HStack {
                Text("The command must speak ACP over stdio. It gets the same read-only evidence tools and permission rules as Claude Code.")
                    .font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Use this agent") { intelligence.refreshAgent() }.buttonStyle(.flow(.secondary, size: .small))
                    .disabled(config.customAgentCommand.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.leading, FlowLayout.rowTextInset).padding(.trailing, 14).padding(.bottom, 11)
    }

    // MARK: Model and effort

    private var modelOption: AgentConfigOption? { AgentConfigOption.model(in: intelligence.agentOptions) }
    private var effortOption: AgentConfigOption? { AgentConfigOption.effort(in: intelligence.agentOptions) }

    private var modelDetail: String {
        guard let option = modelOption else {
            return intelligence.availability == .ready ? "\(intelligence.agentName) doesn’t offer a model choice." : "Shown once \(intelligence.agentName) is ready."
        }
        return "Reported by \(intelligence.agentName) · \(option.choices.count) available"
    }

    /// Current-generation models first; versioned ids (older models) go under "More models".
    private func isCurrent(_ choice: AgentConfigOption.Choice) -> Bool {
        choice.value == "default" || !choice.value.contains(where: \.isNumber)
    }

    private func label(_ choice: AgentConfigOption.Choice) -> String {
        if choice.value == "default" {
            return choice.description.map { "Default (\($0))" } ?? "Default (recommended)"
        }
        return choice.value.lowercased() == "haiku" ? "\(choice.name) · fastest" : choice.name
    }

    @ViewBuilder private var modelPicker: some View {
        if let option = modelOption {
            let current = option.choices.filter(isCurrent)
            let older = option.choices.filter { !isCurrent($0) }
            Picker("", selection: Binding(get: { option.choices.contains { $0.value == config.agentModel } ? config.agentModel : "default" },
                                          set: { value in update { $0.agentModel = value } })) {
                if !option.choices.contains(where: { $0.value == "default" }) { Text("Default").tag("default") }
                ForEach(current, id: \.value) { choice in Text(label(choice)).tag(choice.value) }
                if !older.isEmpty {
                    Section("More models") {
                        ForEach(older, id: \.value) { choice in Text(choice.name).tag(choice.value) }
                    }
                }
            }
            .labelsHidden().frame(maxWidth: 220, alignment: .trailing)
        } else {
            Text(config.agentModel == "default" ? "Default" : config.agentModel.capitalized)
                .font(.system(size: 13)).foregroundStyle(FlowTheme.inkMuted)
        }
    }

    @ViewBuilder private var effortPicker: some View {
        if let option = effortOption {
            let levels = option.choices.filter { $0.value != "default" }
            Picker("", selection: Binding(get: { config.agentEffort }, set: { value in update { $0.agentEffort = value } })) {
                Text("Default").tag("default")
                ForEach(levels, id: \.value) { choice in Text(choice.name).tag(choice.value) }
            }
            .labelsHidden().frame(maxWidth: 195, alignment: .trailing)
        } else {
            Text("Default").font(.system(size: 13)).foregroundStyle(FlowTheme.inkMuted)
        }
    }

    // MARK: - Summaries & privacy

    private static let languages: [(code: String, name: String)] = [
        ("en", "English"), ("hi", "Hindi"), ("kn", "Kannada"), ("ta", "Tamil"), ("te", "Telugu"), ("mr", "Marathi"),
        ("bn", "Bengali"), ("es", "Spanish"), ("fr", "French"), ("de", "German"), ("pt", "Portuguese"), ("ja", "Japanese"),
    ]

    private var privacySummary: String {
        let language = Self.languages.first { $0.code == config.summaryLanguage }?.name ?? config.summaryLanguage
        return [language, config.redactBeforeAI ? "Redaction on" : "Redaction off",
                config.rememberVoices ? "Remember voices" : "Voices off"].joined(separator: " · ")
    }

    private var privacyGroup: some View {
        FlowSettingsGroup(footer: "The agent receives text and timing details. Speaker detection runs on this Mac.") {
            FlowSettingsRow(title: "Summary language", detail: "Mixed-language meetings are summarized in this language; original phrases stay in quotes.", symbol: "globe") {
                Picker("", selection: binding(\.summaryLanguage)) {
                    ForEach(Self.languages, id: \.code) { language in Text(language.name).tag(language.code) }
                }
                .labelsHidden().fixedSize()
            }
            FlowRowDivider()
            FlowSettingsRow(title: "Redact before sending to AI", detail: "Phone numbers, cards, Aadhaar, PAN, bank details, passwords and keys.", symbol: "eye.slash") {
                Toggle("", isOn: binding(\.redactBeforeAI)).labelsHidden().toggleStyle(.switch)
            }
            if config.redactBeforeAI { redactionPreview }
            if config.redactBeforeAI {
                FlowRowDivider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Always redact these words").font(.system(size: 13, weight: .medium))
                    termsEditor
                }.padding(.leading, FlowLayout.rowTextInset).padding(.trailing, 14).padding(.vertical, 12)
            }
            FlowRowDivider()
            FlowSettingsRow(title: "Remember voices", detail: voicesDetail, symbol: "person.wave.2") {
                HStack(spacing: 10) {
                    if !intelligence.voiceprints.load().people.isEmpty {
                        Button { confirmForgetVoices = true } label: { Label("Forget all voices", systemImage: "trash") }
                            .buttonStyle(.flowDestructive)
                    }
                    Toggle("", isOn: binding(\.rememberVoices)).labelsHidden().toggleStyle(.switch)
                }
            }
            .confirmationDialog("Forget every saved voice?", isPresented: $confirmForgetVoices) {
                Button("Forget all voices", role: .destructive) {
                    try? intelligence.voiceprints.eraseAll()
                    controller.objectWillChange.send()
                }
            } message: { Text("People won’t be named automatically until you name them again.") }
            // The recording reminder and pre-meeting brief settings return with their panels (mockup v2, screen 3/4).
        }
    }

    private var voicesDetail: String {
        let count = intelligence.voiceprints.load().people.count
        return "Voiceprints stay on this Mac" + (count > 0 ? " · \(count) \(count == 1 ? "person" : "people")" : "")
    }

    private var redactionPreview: some View {
        let sample = "Call me on +91 98450 12345 and I’ll share the details."
        let redacted = (config.redactor ?? Redactor()).redact(sample).text
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("YOU SAID").font(.system(size: 10, weight: .bold)).tracking(0.6).foregroundStyle(FlowTheme.inkFaint).frame(width: 74, alignment: .leading)
                Text("“\(sample)”").font(.system(size: 12.5))
            }
            .padding(.vertical, 7)
            Rectangle().fill(FlowTheme.line).frame(height: 1)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("THE AI SEES").font(.system(size: 10, weight: .bold)).tracking(0.6).foregroundStyle(FlowTheme.inkFaint).frame(width: 74, alignment: .leading)
                Text("“\(redacted)”").font(.system(size: 12.5))
            }
            .padding(.vertical, 7)
        }
        .padding(.horizontal, 12)
        .background(FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.leading, FlowLayout.rowTextInset).padding(.trailing, 14).padding(.bottom, 11)
    }

    private var termsEditor: some View {
        SettingsFlow(spacing: 6) {
            ForEach(config.redactionTerms, id: \.self) { term in
                HStack(spacing: 4) {
                    Text(term).font(.system(size: 11.5)).lineLimit(1).frame(maxWidth: 230).fixedSize().help(term)
                    Button { update { $0.redactionTerms.removeAll { $0 == term } } } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                        .buttonStyle(.plain).help("Remove \(term)")
                }
                .foregroundStyle(FlowTheme.inkMuted)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(FlowTheme.surfaceMuted, in: Capsule())
                .overlay(Capsule().stroke(FlowTheme.line, lineWidth: 1))
            }
            TextField("Add a word…", text: $newTerm).flowField().frame(width: 120)
                .onSubmit {
                    let term = newTerm.trimmingCharacters(in: .whitespaces)
                    guard !term.isEmpty else { return }
                    update { if !$0.redactionTerms.contains(term) { $0.redactionTerms.append(term) } }
                    newTerm = ""
                }
        }
    }

    // MARK: - Connectors

    private var connectorsGroup: some View {
        let connected = intelligence.connectedPlatforms()
        return VStack(alignment: .leading, spacing: 8) {
            FlowSectionHeader("Connectors", detail: "Tickets from action items only")
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "key").font(.system(size: 11)).foregroundStyle(FlowTheme.inkMuted)
                    Text("Paste an API key — no app setup needed.").font(.system(size: 12, weight: .semibold))
                    Text("No sign-in window, no app registration.").font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FlowTheme.surfaceMuted)
                ForEach(Array(MeetingInsights.TicketPlatform.allCases.enumerated()), id: \.element) { index, platform in
                    if index > 0 { FlowRowDivider() }
                    ConnectorRow(platform: platform, isConnected: connected.contains(platform), controller: controller, intelligence: intelligence)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: FlowLayout.groupRadius, style: .continuous))
            .flowGroupCard()
            FlowFootnote("Keys are stored in your Mac’s secure store and are never shown again after saving. Every ticket still needs your confirmation.")
        }
    }

    // MARK: - Decision log

    private var decisionLogGroup: some View {
        FlowSettingsGroup(footer: "Decisions are written as notes, one per meeting, with links back to the moment they were made. They’re never sent to ticket tools.") {
            FlowSettingsRow(title: "Obsidian", detail: obsidianDetail, symbol: "doc.text") {
                HStack(spacing: 10) {
                    Button("Choose folder…", action: chooseVault).buttonStyle(.flowSecondary)
                    Toggle("", isOn: binding(\.obsidianEnabled)).labelsHidden().toggleStyle(.switch)
                        .disabled(config.obsidianVaultPath.isEmpty)
                }
            }
            if !config.obsidianVaultPath.isEmpty {
                HStack(spacing: 8) {
                    Text("Folder in vault").font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
                    TextField("Decisions", text: binding(\.obsidianFolder)).flowField().frame(width: 180)
                    if !vaultLooksRight {
                        Label("No .obsidian folder here — notes are still written as plain Markdown.", systemImage: "info.circle")
                            .font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint)
                    }
                    Spacer()
                }
                .padding(.leading, FlowLayout.rowTextInset).padding(.trailing, 14).padding(.bottom, 11)
            }
            if let error = intelligence.lastDecisionLogError {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11.5)).foregroundStyle(FlowTheme.warning)
                    .padding(.leading, FlowLayout.rowTextInset).padding(.trailing, 14).padding(.bottom, 11).fixedSize(horizontal: false, vertical: true)
            }
            FlowRowDivider()
            FlowSettingsRow(title: "Notion", detail: "Write decisions to a database", symbol: "tablecells") {
                FlowBadge(text: "Coming later", color: FlowTheme.inkFaint)
            }
            .opacity(0.6)
        }
    }

    private var obsidianDetail: String {
        config.obsidianVaultPath.isEmpty ? "Choose your vault folder."
            : (config.obsidianVaultPath as NSString).abbreviatingWithTildeInPath + (config.obsidianFolder.isEmpty ? "" : "/" + config.obsidianFolder)
    }

    private var vaultLooksRight: Bool {
        FileManager.default.fileExists(atPath: ((config.obsidianVaultPath as NSString).expandingTildeInPath as NSString).appendingPathComponent(".obsidian"))
    }

    private func chooseVault() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use as vault"
        panel.message = "Choose your Obsidian vault folder."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        update { $0.obsidianVaultPath = url.path; $0.obsidianEnabled = true }
    }
}

/// One ticket platform: status, paste-a-key field, Test, Save, Disconnect. The key is verified with one
/// read-only call before it's saved; it's never read back into the field.
private struct ConnectorRow: View {
    let platform: MeetingInsights.TicketPlatform
    let isConnected: Bool
    @ObservedObject var controller: AppController
    @ObservedObject var intelligence: MeetingIntelligence

    @State private var editing = false
    @State private var key = ""
    @State private var working = false
    @State private var result: (ok: Bool, message: String)?

    private var config: MeetingIntelligenceSettings { controller.settings.intelligence }

    private var detail: String {
        switch platform {
        case .linear:
            return "Personal API key" + (config.linearDefaultTeamID.isEmpty ? "" : " · default team \(config.linearDefaultTeamID)")
        case .jira:
            return "Site URL, your email and an API token" + (config.jiraDefaultProject.isEmpty ? "" : " · default project \(config.jiraDefaultProject)")
        case .plain:
            return "API key · used for customer follow-ups"
        }
    }

    private var keyHint: String {
        switch platform {
        case .linear: return "Create one in Linear → Settings → Security & access → Personal API keys."
        case .jira: return "Create the token at id.atlassian.com → Security → API tokens."
        case .plain: return "Create one in Plain → Settings → Machine users → API keys."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Text(TicketPlatformStyle.letter(platform)).font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(TicketPlatformStyle.color(platform), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(TicketPlatformStyle.name(platform)).font(.system(size: 13, weight: .medium))
                        FlowBadge(text: isConnected ? "Connected" : "Not connected", color: isConnected ? FlowTheme.success : FlowTheme.inkFaint,
                                  symbol: isConnected ? "checkmark" : nil)
                    }
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                }
                Spacer()
                if isConnected {
                    Button("Test", action: test).buttonStyle(.flowSecondary).disabled(working)
                    Button("Disconnect") { intelligence.disconnect(platform); result = nil }.buttonStyle(.flowGhost)
                } else if !editing {
                    Button("Add API key…") { editing = true }.buttonStyle(.flowSecondary)
                }
            }
            if editing && !isConnected { form.padding(.leading, 40) }
            if isConnected { defaults.padding(.leading, 40) }
            if let result {
                Label(result.message, systemImage: result.ok ? "checkmark" : "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(result.ok ? FlowTheme.success : FlowTheme.recording)
                    .padding(.leading, 40).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            if platform == .jira {
                labeled("Site URL") {
                    TextField("https://yourteam.atlassian.net", text: Binding(get: { config.jiraSite },
                                                                                 set: { value in _ = controller.updateSettings { $0.intelligence.jiraSite = Self.normalizedSite(value) } }))
                        .flowField()
                }
                HStack(spacing: 10) {
                    labeled("Email") {
                        TextField("you@company.com", text: Binding(get: { config.jiraEmail },
                                                                   set: { value in _ = controller.updateSettings { $0.intelligence.jiraEmail = value.trimmingCharacters(in: .whitespaces) } }))
                            .flowField()
                    }
                    labeled("API token") { SecureField("Paste token", text: $key).flowField() }
                }
            } else {
                SecureField("Paste API key", text: $key).flowField()
            }
            HStack(spacing: 10) {
                Button(action: save) {
                    if working { ProgressView().controlSize(.small) } else { Text("Test & save") }
                }
                .buttonStyle(.flow(.primary, size: .small))
                .disabled(working || key.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel") { editing = false; key = ""; result = nil }.buttonStyle(.flow(.ghost, size: .small))
                Text(keyHint).font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var defaults: some View {
        switch platform {
        case .linear:
            HStack(spacing: 8) {
                Text("Default team key").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                TextField("ENG", text: Binding(get: { config.linearDefaultTeamID },
                                               set: { value in _ = controller.updateSettings { $0.intelligence.linearDefaultTeamID = value.trimmingCharacters(in: .whitespaces) } }))
                    .flowField().frame(width: 100)
                Spacer()
            }
        case .jira:
            HStack(spacing: 8) {
                Text("Default project key").font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                TextField("PAY", text: Binding(get: { config.jiraDefaultProject },
                                               set: { value in _ = controller.updateSettings { $0.intelligence.jiraDefaultProject = value.trimmingCharacters(in: .whitespaces).uppercased() } }))
                    .flowField().frame(width: 100)
                Text(config.jiraSite).font(.system(size: 11)).foregroundStyle(FlowTheme.inkFaint).lineLimit(1)
                Spacer()
            }
        case .plain:
            EmptyView()
        }
    }

    private func labeled<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(FlowTheme.inkMuted)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "yourteam.atlassian.net" → "https://yourteam.atlassian.net".
    static func normalizedSite(_ value: String) -> String {
        var site = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !site.isEmpty, !site.lowercased().hasPrefix("http") { site = "https://" + site }
        while site.hasSuffix("/") { site.removeLast() }
        return site
    }

    private func save() {
        working = true
        result = nil
        Task {
            defer { working = false }
            do {
                let account = try await intelligence.connect(platform, apiKey: key)
                key = ""
                editing = false
                result = (true, "Connected as \(account)")
            } catch {
                result = (false, error.localizedDescription)
            }
        }
    }

    private func test() {
        guard let connector = intelligence.connector(for: platform) else { return }
        working = true
        Task {
            defer { working = false }
            do { result = (true, "Test passed · connected as \(try await connector.verify())") }
            catch { result = (false, error.localizedDescription) }
        }
    }
}
