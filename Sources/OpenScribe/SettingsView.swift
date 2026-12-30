import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: AppController
    @State private var search = ""
    @State private var target: SettingsTopic?
    @FocusState private var searching: Bool
    @State private var microphones: [MicrophoneDevice] = []
    @State private var showClearConfirmation = false
    var section: WorkspaceSection = .general
    @State private var recordingAction: ShortcutAction?
    /// The shortcut being changed, or nil when adding another one.
    @State private var replacingShortcut: KeyShortcut?
    /// Feedback while recording, such as "Add a modifier".
    @State private var captureMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FlowPageHeader(title: section.isSettings ? section.title : "General", subtitle: sectionSubtitle) {
                FlowSearchField(text: $search, prompt: "Find a setting", focus: $searching)
                    .frame(width: 202)
                    .onSubmit { if let first = SettingsTopic.matches(search).first { select(first) } }
                    .onExitCommand { search = ""; searching = false }
            }
            .flowPageColumn()
            .padding(.top, 28).padding(.bottom, 6)
            ScrollViewReader { proxy in
                page
                    .environment(\.settingsTarget, target)
                    .opacity(search.isEmpty ? 1 : 0)
                    .disabled(!search.isEmpty)
                    .accessibilityHidden(!search.isEmpty)
                    .overlay {
                        if !search.isEmpty { SettingsResults(query: search, select: select) }
                    }
                    .task(id: target) {
                        guard let target else { return }
                        await Task.yield()
                        if !Task.isCancelled { proxy.scrollTo(target, anchor: .top) }
                    }
            }
        }
        .background(FlowTheme.background)
        .task { microphones = MicrophoneDevice.available() }
        .onChange(of: controller.settingsDestination, initial: true) { _, destination in
            guard let destination else { return }
            controller.settingsDestination = nil
            select(destination)
        }
        .onChange(of: section) { _, next in
            recordingAction = nil
            search = ""
            if target?.section != next { target = nil }
        }
        .onChange(of: search) { _, text in
            if !text.isEmpty { target = nil; recordingAction = nil }
        }
        .onChange(of: recordingAction) { _, action in controller.setShortcutCaptureActive(action != nil) }
        .onDisappear { controller.setShortcutCaptureActive(false) }
        .onChange(of: controller.workspaceSection) { _, next in
            if next != .shortcuts { recordingAction = nil }
        }
        .alert("Delete all notes?", isPresented: $showClearConfirmation) {
            Button("Delete all", role: .destructive) { controller.clearNotes(); controller.flash("Note history deleted") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(DeleteMessage.allNotes(count: controller.notes.count, synced: controller.cloud.deletedElsewhere(controller.notes.map(\.id))))
        }
    }

    private func select(_ topic: SettingsTopic) {
        search = ""
        searching = false
        target = topic
        controller.workspaceSection = topic.section
    }

    private var page: some View {
        Group {
            switch section {
            case .connections: connectionsTab
            case .ai: ContextAccessView(controller: controller, cloud: controller.cloud)
            case .meetingsAI: MeetingsAISettingsView(controller: controller, intelligence: controller.intelligence)
            case .phone: PhoneLinkView(controller: controller, link: controller.phoneLink)
            case .personalize: personalizationTab
            case .shortcuts: shortcutsTab
            case .privacy: privacyTab
            case .permissions: PermissionsView(controller: controller)
            default: generalTab
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var generalTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowLayout.settingsSpacing) {
                FlowSettingsGroup(title: "Recording") {
                    FlowSettingsRow(title: "Microphone", symbol: "mic") {
                        HStack(spacing: 4) {
                            Picker("Microphone", selection: settingBinding(\.microphoneDeviceUID)) {
                                Text("System default").tag("")
                                ForEach(microphones) { Text($0.name).tag($0.id) }
                                if !controller.settings.microphoneDeviceUID.isEmpty && !microphones.contains(where: { $0.id == controller.settings.microphoneDeviceUID }) {
                                    Text("Selected microphone unavailable").tag(controller.settings.microphoneDeviceUID)
                                }
                            }.labelsHidden().frame(maxWidth: 230, alignment: .trailing)
                            FlowIconButton(symbol: "arrow.clockwise", help: "Refresh microphones") { microphones = MicrophoneDevice.available() }
                        }
                    }
                    FlowRowDivider()
                    FlowSettingsRow(title: "Shortcuts", detail: "Dictation, meetings, and screenshots from any app", symbol: "command") {
                        HStack(spacing: 10) {
                            if let hint = controller.settings.dictationHint { FlowKeycaps(shortcut: hint) }
                            Button("Edit") { controller.workspaceSection = .shortcuts }.buttonStyle(.flowSecondary)
                        }
                    }
                    FlowRowDivider()
                    toggleRow("Paste into the focused app", detail: "Recordings started here are saved to Notes.", symbol: "text.cursor", key: \.pasteIntoFocusedApp)
                    FlowRowDivider()
                    toggleRow("Recording sounds", detail: "Quiet while a meeting is recording.", symbol: "speaker.wave.1", key: \.interactionSounds)
                }.id(SettingsTopic.recording)
                liveDictationGroup
                SettingsDetails(topic: .flowbar, symbol: "waveform", summary: controller.settings.showOverlayWhenIdle ? "Visible when idle · Position and placement" : "Hidden when idle · Position and placement") {
                    FlowSettingsGroup(footer: "Presets follow the pointer between displays. Drag the Flowbar to pin it to one display.") {
                        toggleRow("Keep on screen when idle", detail: "Hover it for dictation, meetings, and screenshots.", symbol: "waveform", key: \.showOverlayWhenIdle)
                        FlowRowDivider()
                        FlowSettingsRow(title: "Can’t find it?", symbol: "scope") {
                            Button("Show me") { controller.revealFlowbar() }.buttonStyle(.flowSecondary)
                        }
                        FlowRowDivider()
                        FlowSettingsRow(title: "Position", symbol: "rectangle.bottomthird.inset.filled") {
                            Picker("Position", selection: Binding(
                                get: { controller.settings.flowbarPlacement == nil ? controller.settings.overlayPosition : "custom" },
                                set: { value in
                                    guard value != "custom" else { return }
                                    controller.updateSettings { $0.overlayPosition = value; $0.flowbarPlacement = nil }
                                })) {
                                Text("Right edge").tag("right")
                                Text("Left edge").tag("left")
                                Text("Bottom center").tag("bottom-center")
                                Text("Bottom left").tag("bottom-left")
                                Text("Bottom right").tag("bottom-right")
                                Text("Top center").tag("top-center")
                                Text("Top right").tag("top-right")
                                if controller.settings.flowbarPlacement != nil { Text("Where I placed it").tag("custom") }
                            }.labelsHidden().fixedSize()
                        }
                    }
                    FlowSettingsGroup(footer: "The line follows your voice. Hands-free dictation stays green so you can tell it’s locked on.") {
                        lineColorRow("Dictation line", symbol: "mic", key: \.dictationLine)
                        FlowRowDivider()
                        lineColorRow("Meeting line", symbol: "person.2.wave.2", key: \.meetingLine)
                    }
                }
                SettingsDetails(topic: .appearance, symbol: "circle.lefthalf.filled", summary: controller.settings.theme.title) {
                    FlowSettingsGroup {
                        HStack(spacing: 12) {
                            ForEach(FlowThemeVariant.allCases) { theme in
                                ThemeChoice(theme: theme, selected: controller.settings.theme == theme) {
                                    controller.updateSettings { $0.theme = theme }
                                }
                            }
                        }.padding(14)
                    }
                }
                FlowSettingsGroup(footer: LoginItem.isAvailable ? nil : "Install OpenScribe in Applications to enable launch at login.") {
                    FlowSettingsRow(title: "Launch at login", symbol: "power") {
                        Toggle("Launch at login", isOn: Binding(get: { controller.launchAtLogin }, set: { controller.setLaunchAtLogin($0) }))
                            .labelsHidden().toggleStyle(.switch)
                    }
                    .disabled(!LoginItem.isAvailable)
                    if controller.loginItemNeedsApproval {
                        FlowRowDivider()
                        FlowSettingsRow(title: "Approval needed", detail: "Allow OpenScribe in Login Items.", symbol: "exclamationmark.triangle") {
                            Button("Open System Settings") { LoginItem.openSystemSettings() }.buttonStyle(.flowSecondary)
                        }
                    }
                }.id(SettingsTopic.startup)
                SettingsDetails(topic: .updates, symbol: "arrow.triangle.2.circlepath", summary: "Version \(UpdateController.shared.currentVersion) · Automatic updates") {
                    UpdateSettingsSection()
                }
            }
            .flowPageBody()
        }
    }

    /// What dictation shows while you speak. Only the display: the saved note is the same either way.
    private var liveDictationGroup: some View {
        let streaming = controller.settings.dictationLiveTranscription
        return FlowSettingsGroup(title: "Live dictation", footer: streaming
                                 ? "Applies to the dictation shortcut, push to talk and the Dictate buttons, during meetings too. Meeting transcripts have their own setting."
                                 : "Live transcription is off, so words appear when you stop. Turn it on in API & Models.") {
            FlowSettingsRow(title: "Show live transcript while dictating",
                            detail: "The latest words appear beside the Flowbar as you speak.", symbol: "captions.bubble") {
                Toggle("Show live transcript while dictating", isOn: settingBinding(\.showLiveDictationText))
                    .labelsHidden().toggleStyle(.switch)
            }
            .disabled(!streaming)
            if !streaming {
                FlowRowDivider()
                FlowSettingsRow(title: "Live transcription", detail: "Transcribe while you speak.", symbol: "waveform") {
                    Button("Open") { controller.openSettings(.live) }.buttonStyle(.flowSecondary)
                }
            }
        }
        .id(SettingsTopic.liveDictation)
    }

    private func toggleRow(_ title: String, detail: String? = nil, symbol: String, key: WritableKeyPath<AppSettings, Bool>) -> some View {
        FlowSettingsRow(title: title, detail: detail, symbol: symbol) {
            Toggle(title, isOn: settingBinding(key)).labelsHidden().toggleStyle(.switch)
        }
    }

    // MARK: - API & Models

    private var connectionsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowLayout.settingsSpacing) {
                VStack(alignment: .leading, spacing: 8) {
                    FlowSectionHeader("Transcription")
                    ProviderConnectionCard(controller: controller, purpose: .speech)
                }.id(SettingsTopic.providers)
                VStack(alignment: .leading, spacing: 8) {
                    FlowSectionHeader("Writing & summaries")
                    ProviderConnectionCard(controller: controller, purpose: .languageModel)
                    FlowFootnote("Each connection has its own model. When both use the same service, you can reuse your saved API key in connection setup.")
                }
                FlowSettingsGroup(title: "Transcription behavior", footer: !controller.settings.dictationLiveTranscription ? "Audio is sent after you stop recording." :
                                    controller.settings.automaticStreaming && StreamingCapability.resolve(controller.settings) != nil
                                    ? "Your current model supports streaming." : "Audio is transcribed at pauses or after 15 seconds.") {
                    FlowSettingsRow(title: "Live transcription", detail: "Start transcribing before the recording ends.", symbol: "waveform") {
                        Toggle("Live transcription", isOn: settingBinding(\.dictationLiveTranscription)).labelsHidden().toggleStyle(.switch)
                    }
                    if controller.settings.speechProvider == .deepgram {
                        FlowRowDivider()
                        FlowSettingsRow(title: "English", detail: DeepgramLanguage.detail(for: controller.settings), symbol: "globe") {
                            Picker("English", selection: settingBinding(\.speechEnglishVariant)) {
                                Text(DeepgramLanguage.automaticTitle()).tag("")
                                ForEach(EnglishVariant.allCases) { Text($0.title).tag($0.rawValue) }
                            }.labelsHidden().fixedSize()
                        }
                    }
                }
                .id(SettingsTopic.live)
                SettingsDetails(topic: .cleanup, symbol: "text.badge.checkmark",
                                summary: controller.settings.cleanupEnabled ? "\(controller.settings.cleanupStrength.title) · \(controller.settings.writingTone.title)" : "Off") {
                    writingBehavior
                }
            }
            .flowPageBody()
        }
    }

    private var writingBehavior: some View {
        VStack(alignment: .leading, spacing: 10) {
            FlowSettingsGroup {
                FlowSettingsRow(title: "Polish my transcripts", detail: "Clean up speech before it becomes a note.", symbol: "text.badge.checkmark") {
                    Toggle("Polish my transcripts", isOn: settingBinding(\.cleanupEnabled)).labelsHidden().toggleStyle(.switch)
                }
                FlowRowDivider()
                FlowSettingsRow(title: "Cleanup strength", detail: controller.settings.cleanupStrength.instruction, symbol: "slider.horizontal.3") {
                    Picker("Cleanup strength", selection: settingBinding(\.cleanupStrength)) {
                        ForEach(CleanupStrength.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        // Segmented controls don't dim themselves when disabled.
                        .opacity(controller.settings.cleanupEnabled ? 1 : 0.5)
                }.disabled(!controller.settings.cleanupEnabled)
                FlowRowDivider()
                FlowSettingsRow(title: "Default tone", detail: "Override this for individual apps in Personalization.", symbol: "textformat") {
                    Picker("Default tone", selection: settingBinding(\.writingTone)) {
                        ForEach(WritingTone.allCases) { Text($0.title).tag($0) }
                    }.labelsHidden().fixedSize()
                }.disabled(!controller.settings.cleanupEnabled)
                FlowRowDivider()
                FlowSettingsRow(title: "Clean up meeting transcripts", detail: "Fix misheard words, punctuation and fillers in each section. Wording otherwise stays as spoken.", symbol: "person.2.wave.2") {
                    Toggle("Clean up meeting transcripts", isOn: settingBinding(\.meetingTranscriptCleanup)).labelsHidden().toggleStyle(.switch)
                }
            }
            if (controller.settings.cleanupEnabled || controller.settings.meetingTranscriptCleanup) && controller.credential(for: .languageModel).isEmpty {
                Label("Add a writing key to enable cleanup and meeting summaries.", systemImage: "key")
                    .font(.system(size: 11.5)).foregroundStyle(FlowTheme.warning).padding(.horizontal, 4)
            }
        }
    }

    private var sectionSubtitle: String {
        switch section {
        case .connections: return "Manage speech, writing and summaries."
        case .ai: return "Share your library with AI apps."
        case .meetingsAI: return "Summaries, privacy and follow-ups."
        case .personalize: return "Your vocabulary, snippets, and app preferences."
        case .shortcuts: return "Keys for dictation, meetings, and screenshots."
        case .privacy: return "Choose what stays on this Mac."
        case .phone: return "Pair Android devices and manage sharing."
        case .permissions: return "Manage access in macOS."
        default: return "Appearance, recording, and everyday preferences."
        }
    }

    private var personalizationTab: some View {
        PersonalizationView(controller: controller)
    }

    // MARK: - Shortcuts

    private var shortcutsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowLayout.settingsSpacing) {
                shortcutBanner
                FlowSettingsGroup(title: "Dictation", footer: "Recordings shorter than half a second are ignored.") {
                    ForEach(Array(ShortcutAction.dictation.enumerated()), id: \.element) { index, action in
                        if index > 0 { FlowRowDivider() }
                        shortcutRow(action)
                    }
                    if ShortcutAction.dictation.contains(where: { controller.settings.shortcuts(for: $0).contains(where: \.isGlobe) }) {
                        FlowRowDivider()
                        FlowSettingsRow(title: "Globe key", detail: "If emoji appears, set “Press Globe key to” to “Do Nothing” in macOS. Use ⌃⌘Space for emoji.", symbol: "globe") {
                            Link("Keyboard Settings…", destination: URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
                                .font(.callout)
                        }
                    }
                }
                .id(SettingsTopic.dictation)
                FlowSettingsGroup(title: "Meetings & screenshots", footer: "Screenshots are added to today’s note, and text in them becomes searchable. Screen Recording access is required.") {
                    ForEach(Array(ShortcutAction.capture.enumerated()), id: \.element) { index, action in
                        if index > 0 { FlowRowDivider() }
                        shortcutRow(action)
                    }
                }
                .id(SettingsTopic.capture)
                FlowSettingsGroup(title: "Clipboard") { shortcutRow(.sendToPhone) }.id(SettingsTopic.send)
                HStack(spacing: 12) {
                    Text("Each action can have several shortcuts. Click one to change it, or + to add another.")
                        .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 4)
                    Spacer(minLength: 12)
                    Button("Restore defaults") { recordingAction = nil; controller.resetShortcuts(); controller.flash("Shortcuts restored") }
                        .buttonStyle(.flowSecondary)
                }
                HotkeyCaptureView(isRecording: Binding(get: { recordingAction != nil }, set: { if !$0 { recordingAction = nil } }),
                                  onInvalid: { captureMessage = $0 }) { shortcut in
                    guard let action = recordingAction else { return }
                    add(shortcut, to: action, replacing: replacingShortcut)
                }.frame(width: 0, height: 0)
            }
            .flowPageBody()
        }
        .onChange(of: recordingAction) { _, _ in captureMessage = nil }
    }

    @ViewBuilder private var shortcutBanner: some View {
        let reasons = controller.hotkeyFailureReasons
        if reasons.values.contains(.needsAccessibility) {
            FlowBanner(symbol: "lock.shield", tint: FlowTheme.warning, title: "Some shortcuts need Accessibility access",
                       detail: "macOS only lets OpenScribe watch \(Self.list(reasons.filter { $0.value == .needsAccessibility }.map(\.key.display))) with Accessibility access.") {
                Button("Allow access") { controller.permissions.openAccessibilitySettings() }.buttonStyle(.flow(.secondary, size: .small))
            }
        } else if !reasons.isEmpty {
            FlowBanner(symbol: "exclamationmark.triangle.fill", tint: FlowTheme.warning, title: "Some shortcuts aren’t active",
                       detail: "\(Self.list(reasons.map(\.key.display))) \(reasons.count == 1 ? "is" : "are") already used by another app or by macOS. Pick a different key.") { EmptyView() }
        }
    }

    private static func list(_ items: [String]) -> String {
        let sorted = items.sorted()
        guard sorted.count > 1 else { return sorted.first ?? "" }
        return sorted.dropLast().joined(separator: ", ") + " and " + sorted.last!
    }

    private func shortcutRow(_ action: ShortcutAction) -> some View {
        let shortcuts = controller.settings.shortcuts(for: action)
        let recording = recordingAction == action
        let detail = recording ? (captureMessage ?? (action.usesRelease
            ? "Press a key combination, tap a single modifier such as Right ⌘, or press a mouse side button. Escape cancels."
            : "Press the new key combination or a mouse side button. Escape cancels.")) : action.detail
        return FlowSettingsRow(title: action.title, detail: detail, symbol: action.symbol) {
            SettingsFlow(spacing: 6, trailing: true) {
                ForEach(shortcuts, id: \.self) { shortcut in
                    ShortcutChip(shortcut: shortcut, problem: controller.shortcutProblem(shortcut),
                                 listening: recording && replacingShortcut == shortcut,
                                 edit: { startRecording(action, replacing: shortcut) },
                                 remove: { recordingAction = nil; controller.removeShortcut(shortcut, from: action) })
                }
                if recording && replacingShortcut == nil {
                    Text("Listening…").font(.system(size: 12, weight: .medium)).foregroundStyle(FlowTheme.accent)
                        .padding(.horizontal, 8).frame(height: 23)
                        .background(FlowTheme.accentSoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else if shortcuts.isEmpty {
                    Text("Not set").font(.system(size: 12)).foregroundStyle(FlowTheme.inkFaint)
                }
                if recording {
                    Button("Cancel") { recordingAction = nil }.buttonStyle(.flow(.secondary, size: .small))
                } else {
                    FlowIconButton(symbol: "plus", help: "Add a shortcut for \(action.title)") { startRecording(action, replacing: nil) }
                }
                Menu {
                    if action.usesRelease {
                        Section("Add a single key or button") {
                            ForEach(ShortcutDefaults.holdPresets, id: \.self) { preset in
                                Button(preset.display) { add(preset, to: action, replacing: nil) }
                                    .disabled(shortcuts.contains(preset))
                            }
                        }
                    }
                    if let fallback = ShortcutDefaults.bindings[action] {
                        Button("Use only the default (\(fallback.display))") { assign(fallback, to: action) }
                    }
                    Divider()
                    Button("Remove all", role: .destructive) { assign(nil, to: action) }.disabled(shortcuts.isEmpty)
                } label: { Image(systemName: "ellipsis") }
                    .flowMenuButton().help("More options")
            }
        }
    }

    private func startRecording(_ action: ShortcutAction, replacing: KeyShortcut?) {
        replacingShortcut = replacing
        captureMessage = nil
        // Re-trigger the capture view even when switching between two chips of the same action.
        if recordingAction == action { recordingAction = nil; DispatchQueue.main.async { recordingAction = action } }
        else { recordingAction = action }
    }

    private func add(_ shortcut: KeyShortcut, to action: ShortcutAction, replacing: KeyShortcut?) {
        recordingAction = nil
        replacingShortcut = nil
        if let displaced = controller.addShortcut(shortcut, to: action, replacing: replacing) {
            controller.flash("\(shortcut.display) moved from “\(displaced.title)”")
        }
    }

    private func assign(_ shortcut: KeyShortcut?, to action: ShortcutAction) {
        recordingAction = nil
        replacingShortcut = nil
        if let displaced = controller.assignShortcut(shortcut, to: action) {
            controller.flash("Removed from “\(displaced.title)”")
        }
    }

    // MARK: - Privacy

    private var privacyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowLayout.settingsSpacing) {
                FlowSettingsGroup(title: "On this Mac", footer: "Notes and meeting history are kept on this Mac. Syncing to OpenScribe Cloud is optional and set up in Connect AI apps.") {
                    FlowSettingsRow(title: "Notes", detail: "Saved dictations and written notes", symbol: "doc.text") {
                        Text("\(controller.notes.count)").font(.system(size: 13)).monospacedDigit().foregroundStyle(FlowTheme.inkMuted)
                    }
                    FlowRowDivider()
                    FlowSettingsRow(title: "Meetings", detail: "Recordings, transcripts, and summaries", symbol: "person.2") {
                        Text("\(controller.meetings.meetings.count)").font(.system(size: 13)).monospacedDigit().foregroundStyle(FlowTheme.inkMuted)
                    }
                    FlowRowDivider()
                    FlowSettingsRow(title: "Keep dictation audio", detail: "Keep audio after successful transcription.", symbol: "waveform") {
                        Toggle("Keep dictation audio", isOn: settingBinding(\.saveRawAudio)).labelsHidden().toggleStyle(.switch)
                    }
                }
                .id(SettingsTopic.storage)
                FlowSettingsGroup(title: "Your providers", footer: "Failed or interrupted dictations keep their audio until you retry or discard them. Meeting audio stays with each meeting until you delete it.") {
                    FlowSettingsRow(title: "Transcription", detail: "Recordings are sent to \(controller.settings.speechProvider.title).", symbol: "mic") {
                        Button("Manage") { controller.workspaceSection = .connections }.buttonStyle(.flowSecondary)
                    }
                    FlowRowDivider()
                    FlowSettingsRow(title: "Writing", detail: controller.settings.cleanupEnabled
                        ? "Cleanup uses \(controller.settings.languageModelProvider.title)." : "Transcript cleanup is off.", symbol: "text.badge.checkmark") {
                        Button("Manage") { controller.workspaceSection = .connections }.buttonStyle(.flowSecondary)
                    }
                }
                .id(SettingsTopic.sharing)
                FlowSettingsGroup(title: "Delete history") {
                    FlowSettingsRow(title: "Clear all notes", detail: "Permanently remove every note from this Mac.", symbol: "trash") {
                        Button("Delete notes…", role: .destructive) { showClearConfirmation = true }
                            .buttonStyle(.flowDestructive).disabled(controller.notes.isEmpty)
                    }
                }.id(SettingsTopic.delete)
            }
            .flowPageBody()
        }
    }

    // MARK: - Helpers

    private func lineColorRow(_ title: String, symbol: String, key: WritableKeyPath<AppSettings, FlowLineColor>) -> some View {
        FlowSettingsRow(title: title, symbol: symbol) {
            HStack(spacing: 14) {
                FlowLineColorPicker(line: settingBinding(key))
                FlowLinePreview(line: controller.settings[keyPath: key])
            }
        }
    }

    private func settingBinding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { controller.settings[keyPath: keyPath] },
            set: { value in controller.updateSettings { $0[keyPath: keyPath] = value } }
        )
    }


}

private struct ThemeChoice: View {
    let theme: FlowThemeVariant
    let selected: Bool
    let action: () -> Void
    private var dark: Bool { theme == .dark }
    var body: some View {
        Button(action: action) {
            VStack(spacing: 9) {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 5) {
                        Circle().fill(FlowTheme.accent).frame(width: 7, height: 7)
                        RoundedRectangle(cornerRadius: 2).fill(FlowTheme.accent.opacity(0.3)).frame(height: 5)
                        RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.2)).frame(height: 5)
                        Spacer(minLength: 0)
                    }.padding(8).frame(width: 42).background(Color.gray.opacity(0.12))
                    VStack(alignment: .leading, spacing: 7) {
                        RoundedRectangle(cornerRadius: 2).fill(dark ? Color.white.opacity(0.6) : Color.black.opacity(0.3)).frame(width: 38, height: 5)
                        RoundedRectangle(cornerRadius: 3).fill(dark ? Color.white.opacity(0.08) : Color.white).frame(height: 22)
                        Spacer(minLength: 0)
                    }.padding(10).frame(maxWidth: .infinity)
                }
                .frame(height: 70)
                .background(dark ? Color(white: 0.12) : Color(white: 0.96))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                HStack(spacing: 5) {
                    if theme == .system { Image(systemName: "circle.lefthalf.filled") }
                    Text(theme.title)
                    if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(FlowTheme.accent) }
                }.font(.system(size: 12, weight: .medium))
            }.padding(8).frame(maxWidth: .infinity)
                .background(selected ? FlowTheme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(selected ? FlowTheme.accent : FlowTheme.line, lineWidth: selected ? 1.5 : 1))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(theme.title + " appearance").accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct HotkeyCaptureView: NSViewRepresentable {
    @Binding var isRecording: Bool
    let onInvalid: (String) -> Void
    let onCapture: (KeyShortcut) -> Void

    func makeNSView(context: Context) -> HotkeyCaptureNSView {
        let view = HotkeyCaptureNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: HotkeyCaptureNSView, context: Context) {
        nsView.onCancel = { isRecording = false }
        nsView.onCapture = onCapture
        nsView.onInvalid = onInvalid
        nsView.isRecording = isRecording
    }

    static func dismantleNSView(_ nsView: HotkeyCaptureNSView, coordinator: ()) {
        nsView.stopRecording()
    }
}

/// Records the next shortcut typed while the Shortcuts page is listening. Global hotkeys are
/// suspended meanwhile, so existing bindings can be re-recorded.
///
/// Accepts a key with modifiers, a function key on its own, or a single modifier pressed and
/// released on its own (recorded with its side, such as Right ⌘).
final class HotkeyCaptureNSView: NSView {
    var onCapture: ((KeyShortcut) -> Void)?
    var onInvalid: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var isRecording = false {
        didSet {
            guard isRecording != oldValue || (isRecording && monitor == nil) else { return }
            if isRecording { startRecording() } else { stopRecording() }
        }
    }

    private var monitor: Any?
    /// A modifier that went down on its own; it becomes the shortcut if it is released untouched.
    private var loneModifier: UInt16?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isRecording { startRecording() }
    }

    func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        loneModifier = nil
    }

    private func startRecording() {
        guard monitor == nil else { return }
        window?.makeFirstResponder(self)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .otherMouseDown]) { [weak self] event in
            guard let self, self.isRecording else { return event }
            return self.handle(event) ? nil : event
        }
    }

    /// Returns true when the event was used.
    func handle(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            let code = event.keyCode
            guard let key = KeyShortcut.modifierKeys[code] else { return false }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift, .function])
            let down = UInt64(event.modifierFlags.rawValue) & key.device != 0 || (code == 63 && flags.contains(.function))
            if down {
                // Only a modifier pressed alone can become a single-key shortcut.
                loneModifier = flags.subtracting(key.generic).subtracting(.function).isEmpty ? code : nil
            } else if loneModifier == code {
                loneModifier = nil
                capture(KeyShortcut(keyCode: code, modifiers: []))
            }
            return true
        }
        loneModifier = nil
        if event.type == .otherMouseDown {
            let modifiers = event.modifierFlags.intersection(ShortcutFormatter.supportedModifiers)
            let shortcut = KeyShortcut.mouse(event.buttonNumber, modifiers: modifiers)
            guard shortcut.isUsable else {
                onInvalid?("Hold ⌘, ⌥ or ⌃ while middle-clicking, or use a side button such as Mouse 4.")
                return true
            }
            capture(shortcut)
            return true
        }
        if event.keyCode == 53 { stopRecording(); onCancel?(); return true }
        let modifiers = event.modifierFlags.intersection(ShortcutFormatter.supportedModifiers)
        let display = ShortcutFormatter.display(keyCode: event.keyCode, modifiers: modifiers, characters: event.charactersIgnoringModifiers)
        let shortcut = KeyShortcut(keyCode: event.keyCode, modifiers: modifiers, display: display)
        guard shortcut.isUsable else {
            onInvalid?("Add a modifier such as ⌘, ⌥ or ⌃ so typing “\(display)” still works, or use an F-key.")
            return true
        }
        capture(shortcut)
        return true
    }

    private func capture(_ shortcut: KeyShortcut) {
        stopRecording()
        onCapture?(shortcut)
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

/// One shortcut in a row: click to change it, × to remove it.
private struct ShortcutChip: View {
    let shortcut: KeyShortcut
    let problem: String?
    let listening: Bool
    let edit: () -> Void
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            if listening {
                Text("Listening…").font(.system(size: 12, weight: .medium)).foregroundStyle(FlowTheme.accent).padding(.horizontal, 4)
            } else {
                if problem != nil {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(FlowTheme.warning)
                }
                FlowKeycaps(shortcut: shortcut.display).opacity(problem == nil ? 1 : 0.5)
            }
        }
        .padding(2)
        // The remove button floats on the corner so hidden chips don't leave gaps between keys.
        .overlay(alignment: .topTrailing) {
            if hovering && !listening {
                Button(action: remove) {
                    Image(systemName: "xmark").font(.system(size: 7, weight: .bold)).foregroundStyle(FlowTheme.ink)
                        .frame(width: 14, height: 14)
                        .background(FlowTheme.surface, in: Circle())
                        .overlay(Circle().stroke(FlowTheme.line, lineWidth: 1))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: -5)
                .help("Remove \(shortcut.display)")
                .accessibilityLabel("Remove \(shortcut.display)")
            }
        }
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hovering || listening ? FlowTheme.surfaceMuted : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: edit)
        .help(problem ?? "Click to change")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Remove \(shortcut.display)", remove)
    }
}
