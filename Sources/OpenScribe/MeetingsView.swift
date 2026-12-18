import AppKit
import AVFoundation
import OpenScribeInsights
import SwiftUI
import UniformTypeIdentifiers

extension MeetingStatus {
    var label: String {
        switch self {
        case .recording: return "Recording"
        case .paused: return "Paused"
        case .saved: return "Not transcribed"
        case .transcribing: return "Transcribing"
        case .summarizing: return "Summarizing"
        case .ready: return "Ready"
        case .interrupted: return "Interrupted"
        case .failed: return "Needs attention"
        }
    }

    var color: Color {
        switch self {
        case .recording: return FlowTheme.recording
        case .paused, .interrupted, .failed: return FlowTheme.warning
        case .saved: return FlowTheme.inkMuted
        case .transcribing, .summarizing: return FlowTheme.accent
        case .ready: return FlowTheme.success
        }
    }
}

struct MeetingsView: View {
    @ObservedObject var controller: AppController
    @ObservedObject private var meetings: MeetingController
    @State private var selectedID: UUID?
    @State private var search = ""
    @State private var browsing = false
    @State private var focused = false

    init(controller: AppController) {
        self.controller = controller
        meetings = controller.meetings
    }

    private var filtered: [MeetingRecord] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return meetings.meetings }
        return meetings.meetings.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.transcript.localizedCaseInsensitiveContains(query)
                || ($0.editedSummary ?? $0.generatedSummary ?? "").localizedCaseInsensitiveContains(query)
                || ($0.userNotes ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private var groups: [(title: String, records: [MeetingRecord])] {
        var result: [(title: String, records: [MeetingRecord])] = []
        for record in filtered {
            let title = Self.groupTitle(record.createdAt)
            if result.last?.title == title { result[result.count - 1].records.append(record) }
            else { result.append((title, [record])) }
        }
        return result
    }

    private var selected: MeetingRecord? {
        selectedID.flatMap { meetings.store.record($0) } ?? (selectedID == nil ? meetings.meetings.first : nil)
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 820
            let showLibrary = compact ? browsing || selected == nil : !focused || selected == nil
            HStack(spacing: 0) {
                if showLibrary {
                    library.frame(width: compact ? geometry.size.width : min(300, geometry.size.width * 0.32))
                    if !compact { Rectangle().fill(FlowTheme.line).frame(width: 1) }
                }
                if !compact || !showLibrary {
                    detail(compact: compact)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(FlowTheme.surface)
                }
            }
        }
        .onChange(of: controller.focusedMeetingID) { _, id in focus(id) }
        .onAppear { focus(controller.focusedMeetingID) }
        .onChange(of: meetings.activeID) { _, id in if let id { focus(id) } }
    }

    @ViewBuilder private func detail(compact: Bool) -> some View {
        if let record = selected {
            MeetingDetailView(record: record, controller: controller, isVisible: controller.workspaceSection == .meetings,
                              compact: compact, toggleLibrary: {
                if compact { browsing = true } else { focused.toggle() }
            }) {
                selectedID = nil
                browsing = true
            }.id(record.id)
        } else if meetings.meetings.isEmpty {
            FlowEmptyState(symbol: "person.2.wave.2", title: "No meetings yet",
                           message: "Record your microphone and the other side of the call, then get a transcript, a summary, and a place for your own notes.") {
                VStack(spacing: 10) {
                    startButton(size: .large)
                    if let shortcut = controller.settings.shortcut(for: .meeting) {
                        HStack(spacing: 6) { FlowKeycaps(shortcut: shortcut.display); Text("from any app") }
                            .font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted)
                    }
                }
            }
        } else {
            FlowEmptyState(symbol: "person.2.wave.2", title: "Select a meeting", message: "Choose a meeting from the list.")
        }
    }

    private func focus(_ id: UUID?) {
        guard let id else { return }
        search = ""
        selectedID = id
        browsing = false
        controller.focusedMeetingID = nil
    }

    // MARK: - Library

    private var library: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Meetings").font(.system(size: 21, weight: .semibold)).tracking(-0.4)
                Spacer()
                if meetings.activeID == nil { startButton(size: .small) }
            }.padding(.horizontal, 16).padding(.top, 28).padding(.bottom, 14)
            FlowSearchField(text: $search, prompt: "Search meetings").padding(.horizontal, 16).padding(.bottom, 12)
            if let error = meetings.store.storageError {
                Label(UserNotice.summary(error), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(FlowTheme.warning).help(error)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
            Rectangle().fill(FlowTheme.line).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(groups, id: \.title) { group in
                        Text(group.title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.8)
                            .foregroundStyle(FlowTheme.inkFaint).padding(.leading, 10).padding(.top, 16).padding(.bottom, 4)
                        ForEach(group.records) { record in
                            MeetingRow(record: record, isActive: meetings.activeID == record.id,
                                       selected: selected?.id == record.id, aiState: controller.intelligence.state(for: record.id)) { selectedID = record.id; browsing = false }
                        }
                    }
                    if !meetings.meetings.isEmpty && filtered.isEmpty {
                        VStack(spacing: 7) {
                            Text("No matching meetings").font(.system(size: 13, weight: .medium)).foregroundStyle(FlowTheme.inkMuted)
                            Button("Clear search") { search = "" }.buttonStyle(.flowGhost)
                        }.frame(maxWidth: .infinity).padding(.vertical, 35)
                    }
                }.padding(.horizontal, 8).padding(.bottom, 20)
            }
        }.background(FlowTheme.background)
    }

    /// Starts right away with the saved sources. The chevron changes those defaults.
    private func startButton(size: FlowButtonStyle.Size) -> some View {
        Menu {
            Toggle("Microphone", isOn: setting(\.meetingMicrophone))
                .disabled(controller.settings.meetingMicrophone && !controller.settings.meetingSystemAudio)
            Toggle("System audio", isOn: setting(\.meetingSystemAudio))
                .disabled(controller.settings.meetingSystemAudio && !controller.settings.meetingMicrophone)
            Divider()
            Toggle("Live transcript", isOn: setting(\.meetingLiveTranscription))
            Toggle("Transcribe & summarize when I stop", isOn: setting(\.meetingSummarize))
            if controller.settings.meetingSystemAudio && !CGPreflightScreenCaptureAccess() {
                Divider()
                Button("Allow system audio…") { controller.openSettings(.calendar) }
            }
        } label: {
            Label("Start", systemImage: "record.circle")
        } primaryAction: {
            controller.startMeeting()
        }
        .menuStyle(.button)
        .buttonStyle(.flow(.primary, size: size))
        .fixedSize()
        .disabled(!controller.canStartMeeting)
        .help("Start recording a meeting. Make sure everyone knows you’re recording.")
    }

    private func setting(_ keyPath: WritableKeyPath<AppSettings, Bool>) -> Binding<Bool> {
        Binding(get: { controller.settings[keyPath: keyPath] }, set: { value in controller.updateSettings { $0[keyPath: keyPath] = value } })
    }

    private static func groupTitle(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.month(.wide).year())
    }
}

private struct MeetingRow: View {
    let record: MeetingRecord
    let isActive: Bool
    let selected: Bool
    var aiState: AISummaryState?
    let action: () -> Void
    @State private var hovering = false

    /// "AI summary queued" while the agent hasn't written this meeting's summary yet.
    private var aiLabel: (text: String, color: Color)? {
        switch aiState?.phase {
        case .queued?, .waiting?: return ("AI summary queued", FlowTheme.accent)
        case .running?: return ("Writing AI summary…", FlowTheme.accent)
        case .failed?: return ("AI summary failed", FlowTheme.warning)
        case .done?, nil: return nil
        }
    }

    private var preview: String? {
        if let text = record.editedSummary ?? record.agentSummary ?? record.summary?.overview.first?.text, !text.isEmpty { return text }
        if let notes = record.userNotes, !notes.isEmpty { return notes }
        return record.segments.first { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.text
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if isActive { Circle().fill(FlowTheme.recording).frame(width: 7, height: 7) }
                    Text(record.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                }.foregroundStyle(FlowTheme.ink)
                if let preview {
                    Text(preview).font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted).lineLimit(2)
                }
                HStack(spacing: 5) {
                    Text(record.createdAt.formatted(date: Calendar.current.isDateInToday(record.createdAt) ? .omitted : .abbreviated, time: .shortened))
                    if record.duration > 0 { Text("·"); Text(FlowFormat.duration(record.duration)).monospacedDigit() }
                    if !isActive && record.status != .ready {
                        Text("·")
                        Text(record.status.label).foregroundStyle(record.status.color)
                    }
                    if !isActive, let aiLabel {
                        Text("·")
                        Label(aiLabel.text, systemImage: "sparkles").labelStyle(.titleAndIcon).foregroundStyle(aiLabel.color)
                    }
                }.font(.system(size: 10.5)).foregroundStyle(FlowTheme.inkFaint).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
            .padding(.horizontal, 12).padding(.vertical, 11)
            .background(selected ? FlowTheme.surfaceHover : hovering ? FlowTheme.surfaceMuted : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay(alignment: .leading) {
                if selected { RoundedRectangle(cornerRadius: 2).fill(FlowTheme.accent).frame(width: 3).padding(.vertical, 12) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Observes the recorder directly so the line moves without redrawing the whole meeting.
private struct MeetingMeter: View {
    @ObservedObject var recorder: AudioRecorder
    let paused: Bool

    var body: some View {
        FlowSquiggle(level: CGFloat(recorder.inputLevel), color: FlowTheme.recording, motion: paused ? .still : .live)
            .frame(width: 54, height: 18)
            .opacity(paused ? 0.5 : 1)
    }
}

// MARK: - Meeting note

struct MeetingDetailView: View {
    let compact: Bool
    let toggleLibrary: (() -> Void)?

    let record: MeetingRecord
    @ObservedObject var controller: AppController
    @ObservedObject private var meetings: MeetingController
    @ObservedObject private var intelligence: MeetingIntelligence
    @ObservedObject private var playback: MeetingPlayback
    let onDeleted: () -> Void
    @State private var player: AVAudioPlayer?
    @State private var playingID: String?
    @State private var showDelete = false
    @State private var showAudio = false
    @State private var shareRecord: MeetingRecord?
    @State private var titleDraft: String?
    @State private var showingTranscript = false
    @State private var notesJump = 0
    @State private var showInsights = false
    @State private var showSources = false
    @State private var restoreSummary = false
    @State private var showErrorDetails = false

    var isVisible: Bool

    init(record: MeetingRecord, controller: AppController, isVisible: Bool = true, compact: Bool = false,
         toggleLibrary: (() -> Void)? = nil, onDeleted: @escaping () -> Void) {
        self.record = record
        _showingTranscript = State(initialValue: controller.meetings.activeID == record.id && record.liveTranscription == true)
        self.controller = controller
        meetings = controller.meetings
        intelligence = controller.intelligence
        playback = controller.playback
        self.onDeleted = onDeleted
        self.isVisible = isVisible
        self.compact = compact
        self.toggleLibrary = toggleLibrary
    }

    private var isActive: Bool { meetings.activeID == record.id }

    private func stopMeetingPlayback() { if playback.meetingID == record.id { playback.stop() } }

    /// The AI agent's structured summary, once it exists. Reading `insightsRevision` refreshes it.
    private var insights: MeetingInsights? {
        _ = intelligence.insightsRevision
        return intelligence.insights(for: record.id)
    }

    private var errorMessage: String? { meetings.error ?? record.lastError ?? meetings.store.storageError }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(FlowTheme.line).frame(height: 1)
            VStack(alignment: .leading, spacing: 14) {
                header
                if isActive { stateStrip }
                if showingTranscript {
                    TranscriptReader(controller: controller, record: record, playingID: playingID, play: play)
                } else {
                    document
                }
            }
            .padding(.horizontal, 28).padding(.top, 20)
            .frame(maxWidth: 880, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
            if playback.meetingID == record.id {
                MeetingPlayerBar(playback: playback, insights: insights)
            }
        }
        .foregroundStyle(FlowTheme.ink)
        // Meetings summarized before titles were generated get one when they're opened.
        .task(id: record.id) { if !isActive, let latest = meetings.store.record(record.id) { intelligence.titleIfNeeded(latest) } }
        .onChange(of: intelligence.insightsRevision) { _, _ in
            if !isActive, let latest = meetings.store.record(record.id) { intelligence.titleIfNeeded(latest) }
        }
        .onDisappear { player?.stop(); stopMeetingPlayback(); saveNotes() }
        .onChange(of: isActive) { _, active in if !active { saveNotes() } }
        .onChange(of: isVisible) { _, visible in
            if !visible { player?.stop(); playingID = nil; stopMeetingPlayback(); saveNotes() }
        }
        .alert("Replace your edited summary?", isPresented: $restoreSummary) {
            Button("Use generated version", role: .destructive) { meetings.store.edit(record.id, \.editedSummary, text: nil) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Your own notes will stay unchanged.") }
        .alert("Delete this meeting and its recording?", isPresented: $showDelete) {
            Button("Delete", role: .destructive) {
                do { player?.stop(); try controller.deleteMeeting(record.id); onDeleted() } catch { meetings.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This permanently removes your notes, the transcript, the summary, and the audio.") }
        .sheet(item: $shareRecord) { snapshot in
            MeetingShareSheet(record: snapshot, controller: controller, cloud: controller.cloud)
        }
        .sheet(isPresented: $showAudio) { audioSheet }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if let toggleLibrary {
                FlowIconButton(symbol: compact ? "chevron.left" : "sidebar.left",
                               help: compact ? "All meetings" : "Toggle meeting list", action: toggleLibrary)
            }
            Button { controller.openDayNote(record.createdAt) } label: {
                Label(Calendar.current.isDateInToday(record.createdAt) ? "Today" : record.createdAt.formatted(.dateTime.month(.abbreviated).day()),
                      systemImage: "calendar")
            }
            .buttonStyle(.flow(.ghost, size: .small)).help("Open this day’s note")
            Spacer()
            if !showingTranscript && (record.editedSummary != nil || generated != nil) {
                FlowIconButton(symbol: "square.and.pencil", help: "Jump to my notes") { notesJump += 1 }
            }
            if isActive {
                FlowIconButton(symbol: "macwindow.on.rectangle", help: "Open floating meeting window") { controller.showMeetingNotes(transcript: showingTranscript) }
            }
            if !isActive, MeetingController.canContinue(currentRecord) {
                Button { controller.continueMeeting(record.id) } label: { Label("Continue", systemImage: "record.circle") }
                    .buttonStyle(.flow(.secondary, size: .small))
                    .disabled(meetings.activeID != nil || meetings.isBusy)
                    .help(meetings.activeID != nil ? "Stop the current meeting to continue this one" : "Record more into this meeting")
            }
            Button { showingTranscript.toggle() } label: {
                Label(showingTranscript ? "Notes" : "Transcript", systemImage: showingTranscript ? "note.text" : "text.quote")
            }.buttonStyle(.flow(.secondary, size: .small))
            if !isActive {
                FlowIconButton(symbol: "square.and.arrow.up", help: "Share meeting") { shareRecord = currentRecord }
            }
            FlowIconButton(symbol: "doc.on.doc", help: "Copy as Markdown") { FlowFormat.copy(currentRecord.markdown); controller.flash("Copied to clipboard") }
            Menu {
                if !isActive, let suggestion = intelligence.titleSuggestion(for: record.id) {
                    Button("Use suggested title “\(suggestion)”") {
                        titleDraft = nil
                        intelligence.useSuggestedTitle(record.id)
                    }
                    Divider()
                }
                if !isActive, MeetingIntelligence.titleSourceText(currentRecord) != nil {
                    Button(intelligence.titling.contains(record.id) ? "Writing a title…" : "Regenerate title") {
                        titleDraft = nil
                        intelligence.regenerateTitle(record.id)
                    }
                    .disabled(intelligence.titling.contains(record.id))
                }
                if !isActive && record.hasSpeech {
                    Button("Generate full summary again") { regenerate() }
                        .disabled(meetings.isBusy || meetings.activeID != nil)
                    if insights == nil {
                        Button("Get AI insights") { intelligence.summarize(record.id) }
                    }
                    if record.editedSummary != nil && generated != nil {
                        Button("Restore generated summary…") { restoreSummary = true }
                    }
                    Divider()
                }
                if !isActive, MeetingController.canContinue(currentRecord) {
                    Button("Continue recording") { controller.continueMeeting(record.id) }
                        .disabled(meetings.activeID != nil || meetings.isBusy)
                }
                Button("Export as Markdown…") { export() }
                Button("Audio & track names…") { showAudio = true }
                Divider()
                Button("Delete meeting…", role: .destructive) { showDelete = true }.disabled(isActive || meetings.isBusy)
            } label: { Image(systemName: "ellipsis") }
                .flowMenuButton().help("Meeting actions")
        }.padding(.horizontal, 20).frame(height: 52)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            MeetingTitleField(store: meetings.store, record: record, draft: $titleDraft)
            HStack(spacing: 7) {
                Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                Text("·")
                if isActive {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in Text(FlowFormat.duration(meetings.elapsed)).monospacedDigit() }
                } else {
                    Text(FlowFormat.duration(record.duration)).monospacedDigit()
                }
                if record.includesMicrophone { Image(systemName: "mic").help(record.microphoneLabel) }
                if record.includesSystemAudio { Image(systemName: "speaker.wave.2").help(record.systemLabel) }
                if !isActive && record.status != .ready {
                    Text("·")
                    Text(record.status.label).foregroundStyle(record.status.color)
                }
                if intelligence.titling.contains(record.id) {
                    Text("·")
                    ProgressView().controlSize(.mini)
                    Text("Writing a title…")
                } else if let error = intelligence.titleErrors[record.id], !isActive {
                    Text("·")
                    Text(error).foregroundStyle(FlowTheme.warning).lineLimit(1).help(error)
                }
            }
            .font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
        }
    }

    // MARK: - State

    /// At most one strip: recording controls, progress, a next step, or a problem.
    @ViewBuilder private var stateStrip: some View {
        if isActive {
            HStack(spacing: 12) {
                if meetings.isRecording || meetings.isPaused {
                    MeetingMeter(recorder: meetings.microphone, paused: meetings.isPaused)
                } else {
                    ProgressView().controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(meetings.isPaused ? "Paused" : meetings.isRecording ? "Recording" : "Finishing…").font(.system(size: 13, weight: .semibold))
                    Text(liveDetail).font(.system(size: 11.5)).foregroundStyle(FlowTheme.inkMuted).lineLimit(1)
                }
                Spacer()
                if meetings.liveError != nil {
                    FlowIconButton(symbol: "arrow.clockwise", help: "Retry live transcript") { meetings.retryLiveTranscription() }
                }
                if !meetings.isRecording && !meetings.isPaused && meetings.isBusy {
                    Button("Finish later") { meetings.cancelProcessing() }.buttonStyle(.flow(.secondary, size: .small))
                } else {
                    Button { if meetings.isPaused { meetings.resume() } else { meetings.userPause() } } label: {
                        Label(meetings.isPaused ? "Resume" : "Pause", systemImage: meetings.isPaused ? "play.fill" : "pause.fill")
                    }.buttonStyle(.flow(.secondary, size: .small)).disabled(meetings.isBusy)
                    Button { meetings.finish() } label: { Label("Stop", systemImage: "stop.fill") }
                        .buttonStyle(.flow(.primary, size: .small)).disabled(meetings.isBusy)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(FlowTheme.recording.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FlowTheme.recording.opacity(0.22), lineWidth: 1))
        } else if meetings.isBusy {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(meetings.progress.isEmpty ? "Working…" : meetings.progress).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                Spacer()
                Button("Cancel") { meetings.cancelProcessing() }.buttonStyle(.flow(.ghost, size: .small))
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(FlowTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if let errorMessage {
            VStack(alignment: .leading, spacing: 8) {
                FlowBanner(symbol: "exclamationmark.circle.fill", tint: FlowTheme.warning, title: UserNotice.summary(errorMessage)) {
                    Button(showErrorDetails ? "Hide details" : "Details") { showErrorDetails.toggle() }.buttonStyle(.flow(.ghost, size: .small))
                    if record.status != .ready || record.segments.isEmpty {
                        Button("Try again") { meetings.process(record.id) }.buttonStyle(.flow(.secondary, size: .small))
                    }
                }
                if showErrorDetails {
                    Text(errorMessage).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(FlowTheme.inkMuted).textSelection(.enabled)
                }
            }
        } else if record.status == .ready && record.clearedTranscript {
            Text("Transcript removed. Your original audio is still available.").font(.callout).foregroundStyle(FlowTheme.inkMuted)
        } else if record.status != .ready || record.segments.isEmpty {
            nextStep(record.segments.isEmpty ? "This meeting hasn’t been transcribed yet." : "Transcription stopped partway.",
                     action: record.segments.isEmpty ? "Transcribe & summarize" : "Resume") { meetings.process(record.id) }
        } else if record.summaryNeedsConfirmation == true {
            HStack {
                Text("Short meeting · \(record.wordCount) words").font(.callout)
                Spacer()
                Button("Skip") { meetings.skipSummary(record.id) }.buttonStyle(.flowGhost)
                Button("Summarize anyway") { meetings.summarizeShortMeeting(record.id) }.buttonStyle(.flowSecondary)
            }
        } else if generated == nil && record.editedSummary == nil {
            nextStep("The transcript is ready.", action: "Create summary") { meetings.process(record.id, summarizeOnly: true) }
        }
        if let notice = record.recoveryNotice {
            FlowBanner(symbol: "exclamationmark.triangle.fill", tint: FlowTheme.warning, title: "Some audio couldn’t be read", detail: notice) { EmptyView() }
        }
    }

    private var liveDetail: String {
        if let notice = meetings.captureNotice { return notice }
        if meetings.isPaused, let error = meetings.error { return UserNotice.summary(error) }
        if let error = meetings.liveError { return UserNotice.summary(error) }
        if meetings.isBusy && !meetings.progress.isEmpty { return meetings.progress }
        if !meetings.liveProgress.isEmpty { return meetings.liveProgress }
        return record.liveTranscription == true ? "Transcript appears as you talk" : "Transcribed when you stop"
    }

    private func nextStep(_ message: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(FlowTheme.accent)
            Text(message).font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted)
            Spacer()
            Button(action, action: perform).buttonStyle(.flow(.primary, size: .small))
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(FlowTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Meeting document

    private var generated: String? { record.agentSummary ?? insights?.document ?? record.generatedSummary }

    private func regenerate() {
        saveNotes()
        if insights != nil { intelligence.summarize(record.id) }
        else { meetings.process(record.id, summarizeOnly: true) }
    }

    private var document: some View {
        ScrollViewReader { proxy in
            GeometryReader { area in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !isActive { stateStrip }
                        if let insights, !insights.topics.isEmpty {
                            MeetingTimeline(record: record, insights: insights, playback: playback) {
                                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("actions", anchor: .top) }
                            } openDecisions: {
                                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("decisions", anchor: .top) }
                            }
                        }
                        if !isActive {
                            MeetingTalkTime(record: record, insights: insights, narrow: area.size.width < 520) { id, name in
                                intelligence.nameVoice(meetingID: record.id, speakerID: id, name: name)
                            }
                        }
                        if let summary = record.editedSummary ?? generated {
                            MeetingEditor(title: "Summary", prompt: "Write a summary…",
                                          text: Binding(get: { summary }, set: { meetings.store.edit(record.id, \.editedSummary, text: $0) }),
                                          minimumHeight: 36)
                            summaryTools
                            Divider()
                        }
                        MeetingEditor(title: "My notes", prompt: isActive
                                      ? "Write down what matters. Your notes guide the summary."
                                      : "Add your thoughts, questions or next steps…",
                                      text: Binding(get: { meetings.store.record(record.id)?.userNotes ?? record.userNotes ?? "" },
                                                    set: { meetings.store.edit(record.id, \.userNotes, text: $0) }),
                                      minimumHeight: isActive ? max(100, area.size.height - 68) : 96)
                        .id("myNotes")
                        if !isActive {
                            AISummaryStatusBanner(meetingID: record.id, intelligence: intelligence)
                            supplement(proxy: proxy, narrow: area.size.width < 690)
                        }
                    }
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: notesJump) { _, _ in
                    withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("myNotes", anchor: .top) }
                }
            }
        }
    }

    private var summaryTools: some View {
        HStack(spacing: 6) {
            if record.editedSummary != nil {
                Text("Edited").foregroundStyle(FlowTheme.inkMuted)
                if generated != nil {
                    Button("Use generated version…") { restoreSummary = true }.buttonStyle(.plain).foregroundStyle(FlowTheme.accent)
                }
            } else {
                Text("AI-generated").foregroundStyle(FlowTheme.inkMuted)
            }
            Spacer()
            if record.hasSpeech {
                Button { regenerate() } label: { Label("Summarize again", systemImage: "arrow.clockwise") }
                    .buttonStyle(.flow(.ghost, size: .small)).disabled(meetings.isBusy || meetings.activeID != nil)
                    .help("Use the latest notes and transcript. Manual edits are kept until you choose the generated version.")
            }
        }.font(.system(size: 11.5))
    }

    @ViewBuilder private func supplement(proxy: ScrollViewProxy, narrow: Bool) -> some View {
        if let insights {
            Divider()
            InsightsActionsView(record: record, insights: insights, intelligence: intelligence, playback: playback,
                                openSettings: controller.openSettings, narrow: narrow)
                .id("actions")
            Divider()
            DisclosureGroup("Highlights, tone & follow-ups", isExpanded: $showInsights) {
                if showInsights {
                    InsightsSummaryView(record: record, insights: insights, intelligence: intelligence, playback: playback,
                                        openActions: { withAnimation { proxy.scrollTo("actions", anchor: .top) } }).padding(.top, 14)
                }
            }
        }
        if let summary = record.summary {
            DisclosureGroup("Transcript references", isExpanded: $showSources) {
                if showSources {
                    VStack(alignment: .leading, spacing: 18) {
                        points("Discussion", summary.overview)
                        points("Decisions", summary.decisions)
                        points("Action items", summary.actions, checklist: true)
                    }.padding(.top, 14)
                }
            }
        }
    }

    private func points(_ title: String, _ points: [MeetingSummary.Point], checklist: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.8).foregroundStyle(FlowTheme.inkFaint)
            if points.isEmpty { Text("None identified.").font(.system(size: 13)).foregroundStyle(FlowTheme.inkMuted) }
            ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if checklist {
                        Image(systemName: "circle").font(.system(size: 10)).foregroundStyle(FlowTheme.accent)
                    } else {
                        Circle().fill(FlowTheme.accent).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(point.text).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(point.sources, id: \.self) { source in
                                    if let segment = record.segments.first(where: { $0.id == source }) {
                                        Button { play(segment) } label: {
                                            Label(segment.timestamp, systemImage: playingID == segment.id ? "stop.fill" : "play.fill")
                                                .font(.system(size: 10.5, weight: .medium)).foregroundStyle(FlowTheme.inkMuted)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(FlowTheme.surfaceMuted, in: Capsule())
                                        }.buttonStyle(.plain).help("Listen to this part")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var audioSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Audio & track names").font(.system(size: 20, weight: .semibold))
            FlowSettingsGroup(title: "Track names", footer: "Used in the transcript and exports.") {
                FlowSettingsRow(title: "Microphone", symbol: "mic") {
                    TextField("Microphone", text: trackLabel(\.microphoneLabel)).flowField().frame(width: 200).disabled(meetings.isBusy)
                }
                FlowRowDivider()
                FlowSettingsRow(title: "System audio", symbol: "speaker.wave.2") {
                    TextField("System audio", text: trackLabel(\.systemLabel)).flowField().frame(width: 200).disabled(meetings.isBusy)
                }
            }
            let chunks = (try? meetings.store.audioChunks(for: record.id)) ?? []
            FlowSettingsGroup(title: "Saved audio", footer: "Recordings stay on this Mac. Deleting the meeting removes its audio.") {
                if chunks.isEmpty {
                    Text(isActive ? "Audio appears here as it’s saved." : "No audio was saved for this meeting.")
                        .font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted).padding(14)
                }
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(chunks.enumerated()), id: \.element.id) { index, chunk in
                            if index > 0 { FlowRowDivider() }
                            HStack(spacing: 10) {
                                FlowIconButton(symbol: playingID == chunk.id ? "stop.fill" : "play.fill",
                                               help: playingID == chunk.id ? "Stop" : "Play", tint: FlowTheme.accent) { play(chunk) }
                                Text(chunk.timestamp).font(.system(size: 12.5, weight: .medium)).monospacedDigit()
                                Text(chunk.track == "microphone" ? record.microphoneLabel : record.systemLabel)
                                    .font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted)
                                Spacer()
                                Text("\(Int(chunk.duration.rounded()))s").font(.system(size: 12)).monospacedDigit().foregroundStyle(FlowTheme.inkFaint)
                            }.padding(.horizontal, 10).padding(.vertical, 6)
                        }
                    }
                }.frame(maxHeight: 260)
            }
            HStack { Spacer(); Button("Done") { showAudio = false }.buttonStyle(.flowPrimary).keyboardShortcut(.defaultAction) }
        }
        .padding(24).frame(width: 480).background(FlowTheme.background).foregroundStyle(FlowTheme.ink)
    }

    // MARK: - Actions

    private var currentRecord: MeetingRecord {
        var current = meetings.store.record(record.id) ?? record
        if current.agentSummary == nil { current.agentSummary = insights?.document }
        if let title = titleDraft?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { current.title = title }
        return current
    }

    private func saveNotes() {
        meetings.store.rename(record.id, to: titleDraft)
        titleDraft = nil
        meetings.store.flush(record.id)
    }

    private func trackLabel(_ keyPath: WritableKeyPath<MeetingRecord, String>) -> Binding<String> {
        Binding(get: { meetings.store.record(record.id)?[keyPath: keyPath] ?? record[keyPath: keyPath] }, set: { value in
            guard var current = meetings.store.record(record.id) else { return }
            current[keyPath: keyPath] = value
            do { try meetings.store.save(current) } catch { meetings.error = error.localizedDescription }
        })
    }

    private func play(_ segment: MeetingSegment) {
        if playingID == segment.id, player?.isPlaying == true { player?.stop(); playingID = nil; return }
        guard let url = meetings.store.audioURL(meetingID: record.id, relativePath: segment.id),
              FileManager.default.fileExists(atPath: url.path) else {
            meetings.error = "That part of the recording is no longer on this Mac."
            return
        }
        do {
            player?.stop()
            let next = try AVAudioPlayer(contentsOf: url)
            player = next
            playingID = segment.id
            guard next.play() else {
                playingID = nil
                meetings.error = "This audio could not be played. Check your audio output and try again."
                return
            }
            // Clear the indicator when this clip ends, unless another one started.
            let id = segment.id
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64((next.duration + 0.2) * 1_000_000_000))
                if playingID == id, player === next, !next.isPlaying { playingID = nil }
            }
        } catch { meetings.error = error.localizedDescription }
    }

    private func export() {
        saveNotes()
        let name = currentRecord.title.isEmpty ? "Meeting" : currentRecord.title
        NoteExporter.save(currentRecord.markdown, suggestedName: name, type: UTType(filenameExtension: "md") ?? .plainText, controller: controller)
    }
}
