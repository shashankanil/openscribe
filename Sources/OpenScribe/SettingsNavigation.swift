import SwiftUI

/// Search destinations point at the same groups the user sees in the settings pages.
enum SettingsTopic: String, CaseIterable, Identifiable {
    case recording = "Recording & pasting", liveDictation = "Live dictation", flowbar = "Flowbar", appearance = "Appearance"
    case startup = "Launch at login", updates = "Updates"
    case dictation = "Dictation shortcuts", capture = "Meetings & screenshots", send = "Send to phone"
    case dictionary = "Dictionary", corrections = "Smart corrections", snippets = "Snippets", styles = "App styles"
    case providers = "Providers & API keys", live = "Live transcription", cleanup = "Writing cleanup"
    case agent = "Summary agent", privacy = "Language, redaction & voices"
    case tickets = "Ticket connectors", decisions = "Decision log"
    case local = "Local AI apps", cloud = "OpenScribe Cloud"
    case pairing = "Pair a phone", talking = "Phone transcription", remote = "Remote access", clipboard = "Clipboard"
    case storage = "Local history", sharing = "Provider access", delete = "Delete history"
    case access = "Dictation permissions", calendar = "Meeting permissions"

    var id: String { rawValue }

    var section: WorkspaceSection {
        switch self {
        case .recording, .liveDictation, .flowbar, .appearance, .startup, .updates: .general
        case .dictation, .capture, .send: .shortcuts
        case .dictionary, .corrections, .snippets, .styles: .personalize
        case .providers, .live, .cleanup: .connections
        case .agent, .privacy, .tickets, .decisions: .meetingsAI
        case .local, .cloud: .ai
        case .pairing, .talking, .remote, .clipboard: .phone
        case .storage, .sharing, .delete: .privacy
        case .access, .calendar: .permissions
        }
    }

    var keywords: String {
        switch self {
        case .recording: "microphone input device paste focused app sound shortcuts"
        case .liveDictation: "show live transcript preview words while speaking push to talk captions"
        case .flowbar: "floating pill overlay position idle show"
        case .appearance: "light dark system theme"
        case .startup: "startup automatically open"
        case .updates: "download automatically background version"
        case .dictation: "push hold talk hands free paste last key globe fn emoji keyboard"
        case .capture: "start stop area window screen key"
        case .send: "clipboard key"
        case .dictionary: "custom vocabulary names terminology words replacements"
        case .corrections: "learn spelling speech hints spoken model"
        case .snippets: "phrases replacement"
        case .styles: "tone applications"
        case .providers: "speech model writing summary transcription server"
        case .live: "streaming dictation audio"
        case .cleanup: "polish transcript strength default tone"
        case .agent: "summarize model effort Claude Code ACP custom"
        case .privacy: "summary private terms remember speaker forget privacy"
        case .tickets: "Linear Jira Plain API keys action items"
        case .decisions: "Obsidian folder vault"
        case .local: "Claude Desktop Code Cursor Windsurf MCP"
        case .cloud: "sign in sync self hosted connector chatgpt screenshots recordings server"
        case .pairing: "Android download network devices QR"
        case .talking: "transcribe locally speech"
        case .remote: "away from home images cloud"
        case .clipboard: "send receive copies"
        case .storage: "notes meetings keep dictation audio"
        case .sharing: "transcription writing"
        case .delete: "clear notes"
        case .access: "microphone accessibility paste"
        case .calendar: "screen recording system audio calendar"
        }
    }

    static func matches(_ search: String) -> [Self] {
        let words = search.split(whereSeparator: \.isWhitespace)
        let phrase = words.joined(separator: " ")
        var direct: [Self] = []
        var related: [Self] = []
        for topic in allCases {
            let index = "\(topic.section.title) \(topic.rawValue) \(topic.keywords)"
            if index.localizedCaseInsensitiveContains(phrase) {
                direct.append(topic)
            } else if words.allSatisfy({ index.localizedCaseInsensitiveContains(String($0)) }) {
                related.append(topic)
            }
        }
        return direct + related
    }
}

private struct SettingsTargetKey: EnvironmentKey {
    static let defaultValue: SettingsTopic? = nil
}

extension EnvironmentValues {
    var settingsTarget: SettingsTopic? {
        get { self[SettingsTargetKey.self] }
        set { self[SettingsTargetKey.self] = newValue }
    }
}

struct SettingsDetails<Content: View>: View {
    let topic: SettingsTopic
    let symbol: String
    let summary: String
    @ViewBuilder let content: () -> Content
    @Environment(\.settingsTarget) private var target
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                FlowSettingsRow(title: topic.rawValue, detail: expanded ? nil : summary, symbol: symbol) {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(FlowTheme.inkMuted)
                }
                .flowGroupCard().contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded { content() }
        }
        .id(topic)
        .onChange(of: target, initial: true) { _, new in if new == topic { expanded = true } }
    }
}

struct SettingsResults: View {
    let query: String
    let select: (SettingsTopic) -> Void

    var body: some View {
        let matches = SettingsTopic.matches(query)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if matches.isEmpty {
                    Text("No matching settings").font(.headline).padding()
                }
                ForEach(matches) { topic in
                    if matches.first != topic { FlowRowDivider() }
                    Button { select(topic) } label: {
                        FlowSettingsRow(title: topic.rawValue, symbol: topic.section.symbol) {
                            Text(topic.section.title).font(.callout).foregroundStyle(FlowTheme.inkMuted)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(FlowTheme.inkFaint)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.flowGroupCard().flowPageBody()
        }
    }
}

/// Wrap variable-length shortcuts and redaction terms without squeezing the row label.
struct SettingsFlow: Layout {
    var spacing: CGFloat
    var trailing = false

    private func rows(_ subviews: Subviews, width: CGFloat) -> [[LayoutSubview]] {
        var result: [[LayoutSubview]] = []
        var used: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if result.isEmpty || used + size.width > width {
                result.append([])
                used = 0
            }
            result[result.count - 1].append(view)
            used += size.width + spacing
        }
        return result
    }

    private func rowSize(_ row: [LayoutSubview]) -> CGSize {
        let sizes = row.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: sizes.reduce(0) { $0 + $1.width } + CGFloat(max(0, sizes.count - 1)) * spacing,
                      height: sizes.map(\.height).max() ?? 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = rows(subviews, width: proposal.width ?? .infinity).map(rowSize)
        return CGSize(width: sizes.map(\.width).max() ?? 0,
                      height: sizes.reduce(0) { $0 + $1.height } + CGFloat(max(0, sizes.count - 1)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width + 0.5) {
            let size = rowSize(row)
            var x = trailing ? bounds.maxX - size.width : bounds.minX
            for view in row {
                view.place(at: CGPoint(x: x, y: y + size.height / 2), anchor: .leading, proposal: .unspecified)
                x += view.sizeThatFits(.unspecified).width + spacing
            }
            y += size.height + spacing
        }
    }
}
