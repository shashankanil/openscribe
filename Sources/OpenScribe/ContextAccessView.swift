import AppKit
import SwiftUI

/// Settings → AI → Connect AI apps: connect notes and meetings to LLM apps, locally or through OpenScribe Cloud.
struct ContextAccessView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var cloud: CloudSyncController
    @State private var confirmDelete = false
    @State private var showAdvanced = false
    @State private var serverDraft = ""

    private var localServer: URL? { CloudSyncController.localServerURL }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowLayout.settingsSpacing) {
                localSection.id(SettingsTopic.local)
                cloudSection.id(SettingsTopic.cloud)
                FlowFootnote("AI apps can search and read notes and meetings. They cannot change or delete them.")
            }
            .flowPageBody()
        }
        .alert("Delete everything in OpenScribe Cloud?", isPresented: $confirmDelete) {
            Button("Delete cloud data", role: .destructive) {
                Task { if await cloud.deleteCloudData() { controller.flash("Cloud data deleted") } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Synced notes and meetings, sessions and connector access are removed from the server. Everything on this Mac stays.")
        }
        .onAppear { serverDraft = controller.settings.cloudServerURL }
        .task { await cloud.checkAccount() }
    }

    // MARK: Local

    private var localSection: some View {
        FlowSettingsGroup(title: "On this Mac", footer: localServer == nil ? unavailable
                          : "Works offline and needs no account. The AI app runs OpenScribe’s helper, which reads your library directly from this Mac.") {
            FlowSettingsRow(title: "Claude Desktop", detail: "Adds OpenScribe to Claude Desktop’s MCP servers. Restart Claude afterwards.",
                            symbol: "macwindow") {
                Button("Add to Claude Desktop") { addToClaudeDesktop() }
                    .buttonStyle(.flowSecondary).disabled(localServer == nil)
            }
            FlowRowDivider()
            FlowSettingsRow(title: "Claude Code", detail: "Run this once in Terminal.", symbol: "terminal") {
                copyButton("Copy command", value: claudeCodeCommand, confirmation: "Command copied")
            }
            if let command = claudeCodeCommand {
                commandPreview(command)
            }
            FlowRowDivider()
            FlowSettingsRow(title: "Cursor, Windsurf and other MCP apps", detail: "Paste this into the app’s MCP server settings.",
                            symbol: "curlybraces") {
                copyButton("Copy config", value: jsonConfig, confirmation: "Config copied")
            }
        }
    }

    private var unavailable: String { "The local helper isn’t included in this development build. Install OpenScribe from a release to connect AI apps on this Mac." }

    private var claudeCodeCommand: String? {
        localServer.map { "claude mcp add openscribe -- \"\($0.path)\"" }
    }

    private var jsonConfig: String? {
        guard let localServer else { return nil }
        let config: [String: Any] = ["mcpServers": ["openscribe": ["command": localServer.path]]]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func addToClaudeDesktop() {
        guard let localServer else { return }
        do {
            try CloudSyncController.installInClaudeDesktop(server: localServer)
            controller.flash("Added. Restart Claude Desktop to see OpenScribe.")
        } catch {
            controller.notify("Couldn’t update Claude Desktop: \(error.localizedDescription)")
        }
    }

    // MARK: Cloud

    var cloudSection: some View {
        let status = status
        return         VStack(alignment: .leading, spacing: 12) {
            if let error = cloud.error {
                FlowBanner(symbol: "exclamationmark.triangle.fill", tint: FlowTheme.warning, title: "OpenScribe Cloud", detail: error) {
                    if !cloud.signedIn { Button("Sign in") { cloud.signIn() }.buttonStyle(.flowSecondary) }
                }
            }
            FlowSettingsGroup(title: "Anywhere with OpenScribe Cloud", footer: cloudFooter) {
                switch cloud.account {
                case .signedOut:
                    FlowSettingsRow(title: "claude.ai, ChatGPT and your phone",
                                    detail: "Sign in with Google, then choose whether to sync your notes, summaries, action items and transcripts. Screenshots and recordings are optional.",
                                    symbol: "icloud") {
                        Button("Sign in with Google") { cloud.signIn() }.buttonStyle(.flowPrimary)
                    }
                case .signingIn:
                    FlowSettingsRow(title: "Finish signing in in your browser", detail: "OpenScribe opens again when you’re done.", symbol: "icloud") {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { cloud.cancelSignIn() }.buttonStyle(.flowSecondary)
                    }
                case let .signedIn(email):
                    if let notice = status.signInAgain {
                        FlowSettingsRow(title: notice.title, detail: notice.detail, symbol: "person") {
                            signOutButton
                            Button("Sign in with Google") { cloud.signIn() }.buttonStyle(.flowPrimary)
                        }
                    } else {
                        FlowSettingsRow(title: email, detail: "Signed in to OpenScribe Cloud", symbol: "person") { signOutButton }
                    }
                    FlowRowDivider()
                    if let notice = status.heldNotice {
                        FlowSettingsRow(title: notice.title, detail: notice.detail, symbol: "cloud") {
                            Button("Add to this account") { cloud.uploadHeldDocuments() }.buttonStyle(.flowSecondary)
                                .accessibilityHint(notice.detail)
                        }
                        .disabled(!controller.settings.cloudSyncEnabled)
                        FlowRowDivider()
                    }
                    FlowSettingsRow(title: "Sync notes and meetings", detail: status.syncDetail(), symbol: "arrow.triangle.2.circlepath") {
                        HStack(spacing: 10) {
                            if cloud.syncing { ProgressView().controlSize(.small) }
                            Button("Sync now") { Task { await cloud.syncNow() } }
                                .buttonStyle(.flowSecondary).disabled(cloud.syncing || !controller.settings.cloudSyncEnabled)
                            Toggle("Sync notes and meetings", isOn: Binding(get: { controller.settings.cloudSyncEnabled }, set: { value in
                                controller.updateSettings { $0.cloudSyncEnabled = value }
                                if value { cloud.scheduleSync(after: 0) }
                            })).labelsHidden().toggleStyle(.switch)
                        }
                    }
                    if let notice = status.refusedNotice {
                        FlowRowDivider()
                        FlowSettingsRow(title: notice.title, detail: notice.detail, symbol: "exclamationmark.triangle", tint: FlowTheme.warning) {
                            Button("Show", action: showRefused).buttonStyle(.flowSecondary)
                                .accessibilityLabel("Show “\(firstRefusedTitle ?? "")”")
                        }
                    }
                    FlowRowDivider()
                    FlowSettingsRow(title: "Include screenshots", detail: "Screenshots from your day notes, so AI apps can look at them.",
                                    symbol: "photo") {
                        mediaToggle("Include screenshots", \.cloudSyncScreenshots)
                    }
                    .disabled(!controller.settings.cloudSyncEnabled)
                    FlowRowDivider()
                    FlowSettingsRow(title: "Include meeting recordings",
                                    detail: "Each meeting’s audio, compressed to about 20 MB an hour. Transcripts and summaries sync either way.",
                                    symbol: "waveform") {
                        mediaToggle("Include meeting recordings", \.cloudSyncRecordings)
                    }
                    .disabled(!controller.settings.cloudSyncEnabled)
                    FlowRowDivider()
                    if controller.settings.cloudMediaReviewPending {
                        FlowSettingsRow(title: "Review media sync", detail: "Uploads are paused. Choose the files to include above, then apply to remove unchecked files from the cloud on the next sync. Local originals stay on this Mac.", symbol: "hand.raised") {
                            Button("Apply choices") {
                                controller.updateSettings { $0.cloudMediaReviewPending = false }
                                cloud.scheduleSync(after: 0)
                            }.buttonStyle(.flowSecondary)
                        }.disabled(!controller.settings.cloudSyncEnabled)
                        FlowRowDivider()
                    }
                    FlowSettingsRow(title: "Connector URL", detail: "In claude.ai or ChatGPT, add a custom connector with this URL and sign in with the same Google account.",
                                    symbol: "link") {
                        copyButton("Copy URL", value: cloud.mcpURL, confirmation: "Connector URL copied")
                    }
                    commandPreview(cloud.mcpURL)
                    FlowRowDivider()
                    FlowSettingsRow(title: "Delete cloud data", detail: "Remove everything stored for this account and sign out.", symbol: "trash") {
                        Button("Delete…", role: .destructive) { confirmDelete = true }.buttonStyle(.flowDestructive)
                    }
                }
            }
            DisclosureGroup(isExpanded: $showAdvanced) {
                HStack(spacing: 8) {
                    TextField(CloudSyncController.defaultServer, text: $serverDraft)
                        .flowField().font(.system(size: 12, design: .monospaced))
                    Button("Save") {
                        let value = serverDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard value.isEmpty || URL(string: value)?.scheme?.hasPrefix("http") == true else {
                            controller.notify("Enter a full server address, starting with https://")
                            return
                        }
                        controller.updateSettings { $0.cloudServerURL = value }
                        controller.flash(value.isEmpty ? "Using OpenScribe Cloud" : "Server saved")
                    }.buttonStyle(.flowSecondary).disabled(serverDraft == controller.settings.cloudServerURL)
                }.padding(.top, 8)
                Text("Run your own copy of OpenScribe Cloud on Cloudflare (see cloud/README.md) and enter its address. Leave empty for the hosted service.")
                    .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted).padding(.top, 4)
            } label: {
                Text("Self-hosted server").font(.system(size: 12, weight: .medium)).foregroundStyle(FlowTheme.inkMuted)
            }
            .padding(.horizontal, 4)
        }
    }

    private func mediaToggle(_ label: String, _ key: WritableKeyPath<AppSettings, Bool>) -> some View {
        Toggle(label, isOn: Binding(get: { controller.settings[keyPath: key] }, set: { value in
            controller.updateSettings { $0[keyPath: key] = value }
            cloud.scheduleSync(after: 0)
        }))
        .labelsHidden().toggleStyle(.switch)
    }

    private var signOutButton: some View {
        Button("Sign out") { Task { await cloud.signOut() } }.buttonStyle(.flowSecondary)
    }

    var status: CloudSyncStatus {
        var email = ""
        if case let .signedIn(address) = cloud.account { email = address }
        let meetings = cloud.refused.filter(\.isMeeting).count
        return CloudSyncStatus(email: email, access: cloud.access, enabled: controller.settings.cloudSyncEnabled, syncing: cloud.syncing,
                               failed: cloud.error != nil, mediaProgress: cloud.mediaProgress, documentCount: cloud.documentCount,
                               lastSync: cloud.lastSync, held: cloud.held, heldAccount: cloud.heldAccount,
                               refused: .init(notes: cloud.refused.count - meetings, meetings: meetings), firstRefusedTitle: firstRefusedTitle)
    }

    private var firstRefusedTitle: String? {
        guard let first = cloud.refused.first else { return nil }
        return first.isMeeting ? controller.meetings.store.record(first.id)?.title : controller.store.note(withID: first.id)?.displayTitle
    }

    private func showRefused() {
        guard let first = cloud.refused.first else { return }
        if first.isMeeting { controller.openMeeting(first.id) } else { controller.openNote(first.id) }
    }

    private var cloudFooter: String {
        cloud.signedIn
            ? "Connected assistants can read synced text. Allow file access separately when connecting. Anyone with a shared file link can use it for up to one hour. Turning a file type off removes its synced copies on the next sync."
            : "Optional. Turn on sync after signing in to share your library."
    }

    // MARK: Helpers

    private func copyButton(_ title: String, value: String?, confirmation: String) -> some View {
        Button(title) {
            guard let value else { return }
            FlowFormat.copy(value)
            controller.flash(confirmation)
        }
        .buttonStyle(.flowSecondary).disabled(value == nil)
    }

    private func commandPreview(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(FlowTheme.inkMuted)
            .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.leading, FlowLayout.rowTextInset).padding(.trailing, 14).padding(.bottom, 11)
    }
}
