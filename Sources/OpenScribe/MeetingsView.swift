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
    @ObservedObject private var remote: RemoteMeetings
    @ObservedObject private var cloud: CloudSyncController
    @State private var selection: MeetingSelection?
    @State private var search = ""
    @State private var browsing = false
    @State private var focused = false

    /// `cloud` is replaced in tests.
    init(controller: AppController, cloud: CloudSyncController? = nil) {
        self.controller = controller
        meetings = controller.meetings
        remote = controller.remoteMeetings
        self.cloud = cloud ?? controller.cloud
    }

    private func selected(in listing: MeetingListing) -> MeetingItem? {
        guard let selection else { return listing.items.first }
        return listing.items.first { $0.id == selection }
    }

    var body: some View {
        // Sorted, filtered and grouped once per update.
        let listing = MeetingListing(local: meetings.meetings, remote: remote.meetings, search: search)
        let selected = selected(in: listing)
        GeometryReader { geometry in
            let compact = geometry.size.width < 820
            let showLibrary = compact ? browsing || selected == nil : !focused || selected == nil
            HStack(spacing: 0) {
                if showLibrary {
                    library(listing, selected: selected?.id).frame(width: compact ? geometry.size.width : min(300, geometry.size.width * 0.32))
                    if !compact { Rectangle().fill(FlowTheme.line).frame(width: 1) }
                }
                if !compact || !showLibrary {
                    detail(selected, isEmpty: listing.items.isEmpty, compact: compact)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(FlowTheme.surface)
                }
            }
        }
        .onChange(of: controller.focusedMeetingID) { _, id in focus(id) }
        .onAppear { focus(controller.focusedMeetingID) }
        .onChange(of: meetings.activeID) { _, id in if let id { focus(id) } }
        // The meeting shown first stays open when a newer one arrives from another device.
        .onChange(of: selected?.id, initial: true) { _, id in if selection == nil { selection = id } }
    }

    @ViewBuilder private func detail(_ selected: MeetingItem?, isEmpty: Bool, compact: Bool) -> some View {
        let toggleLibrary = { if compact { browsing = true } else { focused.toggle() } }
        switch selected {
        case let .local(record):
            MeetingDetailView(record: record, controller: controller, isVisible: controller.workspaceSection == .meetings,
                              compact: compact, toggleLibrary: toggleLibrary) {
                selection = nil
                browsing = true
            }.id(record.id)
        case let .remote(meeting):
            RemoteMeetingView(meeting: meeting, compact: compact, toggleLibrary: toggleLibrary) {
                FlowFormat.copy(meeting.markdown)
                controller.flash("Copied to clipboard")
            }.id(meeting.id)
        case nil where isEmpty:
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
        case nil:
            FlowEmptyState(symbol: "person.2.wave.2", title: "Select a meeting", message: "Choose a meeting from the list.")
        }
    }

    private func focus(_ id: UUID?) {
        guard let id else { return }
        search = ""
        selection = .local(id)
        browsing = false
        controller.focusedMeetingID = nil
    }

    // MARK: - Library

    private func library(_ listing: MeetingListing, selected: MeetingSelection?) -> some View {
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
                    ForEach(listing.groups, id: \.title) { group in
                        Text(group.title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.8)
                            .foregroundStyle(FlowTheme.inkFaint).padding(.leading, 10).padding(.top, 16).padding(.bottom, 4)
                        ForEach(group.items) { item in
                            let open = { selection = item.id; browsing = false }
                            switch item {
                            case let .local(record):
                                MeetingRow(record: record, isActive: meetings.activeID == record.id, selected: selected == item.id,
                                           onlyHere: cloud.onlyHere.contains(record.id), aiState: controller.intelligence.state(for: record.id), action: open)
                            case let .remote(meeting):
                                RemoteMeetingRow(meeting: meeting, selected: selected == item.id, action: open)
                            }
                        }
                    }
                    if !listing.items.isEmpty && listing.filtered.isEmpty {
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
}

private struct MeetingRow: View {
    let record: MeetingRecord
    let isActive: Bool
    let selected: Bool
    /// Deleted on another device and kept here.
    var onlyHere = false
    var aiState: AISummaryState?
    let action: () -> Void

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
        MeetingRowBody(title: record.title, preview: preview, isActive: isActive, selected: selected, action: action) {
            MeetingRowTime(date: record.createdAt, duration: record.duration)
            if !isActive && record.status != .ready {
                Text("·")
                Text(record.status.label).foregroundStyle(record.status.color)
            }
            if !isActive, let aiLabel {
                Text("·")
                Label(aiLabel.text, systemImage: "sparkles").labelStyle(.titleAndIcon).foregroundStyle(aiLabel.color)
            }
            if onlyHere { Text("·"); Text("Only on this Mac") }
        }
    }
}

private struct RemoteMeetingRow: View {
    let meeting: RemoteMeeting
    let selected: Bool
    let action: () -> Void

    var body: some View {
        MeetingRowBody(title: meeting.title, preview: meeting.preview, selected: selected, action: action) {
            Image(systemName: "cloud").accessibilityHidden(true)
            MeetingRowTime(date: meeting.createdAt, duration: meeting.duration)
            Text("·")
            Text("Other device")
        }
    }
}

private struct MeetingRowTime: View {
    let date: Date
    let duration: TimeInterval

    var body: some View {
        // Today and Yesterday are in the group's title.
        Text(date.formatted(date: MeetingListing.dayName(date) == nil ? .abbreviated : .omitted, time: .shortened))
        if duration > 0 { Text("·"); Text(FlowFormat.minutes(duration)).monospacedDigit() }
    }
}

private struct MeetingRowBody<Details: View>: View {
    let title: String
    let preview: String?
    var isActive = false
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let details: () -> Details
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if isActive { Circle().fill(FlowTheme.recording).frame(width: 7, height: 7) }
                    Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                }.foregroundStyle(FlowTheme.ink)
                if let preview {
                    Text(preview).font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted).lineLimit(2)
                }
                HStack(spacing: 5) { details() }
                    .font(.system(size: 10.5)).foregroundStyle(FlowTheme.inkFaint).lineLimit(1)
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
    @State private var tab = MeetingTab.notes
    /// The part of the notes to scroll to.
    @State private var jump: String?
    @State private var transcriptStart: MeetingInsights.Topic?
    @State private var expanded: Set<String> = []
    @State private var editingSummary = false
    /// Who spoke when, known before the summary is written.
    @State private var spoken: InsightsTranscript?
    @State private var voices: MeetingInsights?
    @State private var showSources = false
    @State private var restoreSummary = false
    @State private var showErrorDetails = false

    var isVisible: Bool

    init(record: MeetingRecord, controller: AppController, isVisible: Bool = true, compact: Bool = false,
         toggleLibrary: (() -> Void)? = nil, onDeleted: @escaping () -> Void) {
        self.record = record
        _tab = State(initialValue: controller.meetings.activeID == record.id && record.liveTranscription == true ? .transcript : .notes)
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

    private var people: MeetingParticipation { MeetingParticipation(record: record, insights: insights ?? voices) }

    private var outline: MeetingOutline? { insights.map { MeetingOutline(record: record, insights: $0) } }

    private var errorMessage: String? { meetings.error ?? record.lastError ?? meetings.store.storageError }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(FlowTheme.line).frame(height: 1)
            VStack(alignment: .leading, spacing: 14) {
                header
                if isActive { stateStrip }
                let people = people
                tabs(people)
                switch tab {
                case .people where !isActive: peopleTab
                case .transcript:
                    TranscriptReader(controller: controller, record: record, playingID: playingID, play: listen,
                                     turns: people.estimated ? [] : spoken?.turns ?? [],
                                     names: Dictionary(people.rows.map { ($0.speakerId, people.label($0)) }, uniquingKeysWith: { first, _ in first }),
                                     outline: outline.flatMap { $0.topics.isEmpty ? nil : $0 }, startAt: transcriptStart)
                default: document
                }
            }
            .padding(.horizontal, 28).padding(.top, 20)
            .frame(maxWidth: 880, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
            if playback.meetingID == record.id {
                MeetingPlayerBar(playback: playback, outline: outline)
            }
        }
        .foregroundStyle(FlowTheme.ink)
        // Meetings summarized before titles were generated get one when they're opened.
        .task(id: record.id) { if !isActive, let latest = meetings.store.record(record.id) { intelligence.titleIfNeeded(latest) } }
        .onChange(of: intelligence.insightsRevision, initial: true) { _, _ in loadVoices() }
        .onChange(of: intelligence.state(for: record.id)) { _, _ in loadVoices() }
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

    private func loadVoices() {
        spoken = intelligence.transcript(for: record.id)
        voices = intelligence.voices(for: record.id, in: spoken)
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
            if isActive {
                FlowIconButton(symbol: "macwindow.on.rectangle", help: "Open floating meeting window") { controller.showMeetingNotes(transcript: tab == .transcript) }
            }
            if !isActive, MeetingController.canContinue(currentRecord) {
                Button { controller.continueMeeting(record.id) } label: { Label("Continue", systemImage: "record.circle") }
                    .buttonStyle(.flow(.secondary, size: .small))
                    .disabled(meetings.activeID != nil || meetings.isBusy)
                    .help(meetings.activeID != nil ? "Stop the current meeting to continue this one" : "Record more into this meeting")
            }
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
            SettingsFlow(spacing: 7) {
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
                if !isActive {
                    if let count = insights?.topics.count, count > 0 { Text("·"); Text("\(count) discussion\(count == 1 ? "" : "s")") }
                    let people = people
                    if !people.estimated { Text("·"); Text("\(people.rows.count) speaker\(people.rows.count == 1 ? "" : "s")") }
                    if insights != nil {
                        Button { listen(0) } label: { Label("Play", systemImage: "play.fill") }
                            .buttonStyle(.plain).foregroundStyle(FlowTheme.accent).help("Play from the start")
                    }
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

    private func listen(_ seconds: Double) { Task { await playback.play(meetingID: record.id, from: seconds) } }

    /// While recording, a passage plays on its own; the whole meeting can be played once it's finished.
    private func listen(_ segment: MeetingSegment) { if isActive { play(segment) } else { listen(segment.start) } }

    private func rename(_ changes: [String: String?]) { intelligence.nameVoices(meetingID: record.id, changes: changes) }

    /// Opens a project or topic in the notes, down to one discussion when given.
    private func open(_ section: MeetingOutline.Section, _ topic: MeetingInsights.Topic?) {
        expanded.insert(section.id)
        tab = .notes
        jump = section.isGroup ? topic?.id ?? section.id : section.id
    }

    private func tabs(_ people: MeetingParticipation) -> some View {
        HStack(spacing: 6) {
            FlowTabs(items: [(.notes, "Notes"), (.transcript, "Transcript")] + (isActive || people.rows.isEmpty ? [] : [(.people, "People")]),
                     selection: Binding(get: { tab }, set: { transcriptStart = nil; tab = $0 }))
            Spacer()
            if tab == .notes, !isActive, record.editedSummary != nil || generated != nil {
                Menu {
                    ForEach(contents, id: \.id) { part in Button(part.title) { jump = part.id } }
                } label: { Image(systemName: "list.bullet") }
                    .flowMenuButton().help("Jump to a section").accessibilityLabel("Jump to a section")
            }
        }
    }

    /// The sections on the page, for the jump menu.
    private var contents: [(id: String, title: String)] {
        let outline = outline
        return [("summary", "Summary", true), ("decisions", "Decisions", insights?.decisions.isEmpty == false),
                ("updates", outline?.title ?? "", outline?.sections.isEmpty == false),
                ("actions", "Action items", insights?.actionItems.isEmpty == false),
                ("blockers", "Blockers", insights?.blockers?.isEmpty == false),
                ("questions", "Open questions", insights?.openQuestions.isEmpty == false),
                ("parking", "Parking lot", insights?.parkingLot.isEmpty == false),
                ("drafts", "Follow-up drafts", insights?.followUpEmails.isEmpty == false),
                ("myNotes", "My notes", true)].filter(\.2).map { ($0.0, $0.1) }
    }

    private var peopleTab: some View {
        ScrollView {
            MeetingPeopleView(record: record, insights: insights, people: people, outline: outline, turns: spoken?.turns ?? [], playhead: playhead,
                              open: open, play: listen, onNames: rename)
                .padding(.bottom, 28)
        }
    }

    private var playhead: Double? { playback.meetingID == record.id ? playback.position : nil }

    private var document: some View {
        ScrollViewReader { proxy in
            GeometryReader { area in
                let outline = outline
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !isActive {
                            stateStrip
                            names
                        }
                        if let outline, !outline.topics.isEmpty {
                            MeetingTimeline(outline: outline, playhead: playhead, open: open) { timelineLinks }.zIndex(1)
                        }
                        summary.id("summary")
                        if !isActive { AISummaryStatusBanner(meetingID: record.id, intelligence: intelligence) }
                        if !isActive, let insights, let outline {
                            Divider()
                            InsightsActionsView(record: record, insights: insights, outline: outline, intelligence: intelligence,
                                                openSettings: controller.openSettings, narrow: area.size.width < 560, expanded: $expanded,
                                                play: listen, openTranscript: { transcriptStart = $0; tab = .transcript }, onName: { rename([$0: $1]) })
                            if !insights.followUpEmails.isEmpty { FollowUpDrafts(record: record, insights: insights).id("drafts") }
                        }
                        if !isActive { references }
                        MeetingEditor(title: "My notes", prompt: isActive
                                      ? "Write down what matters. Your notes guide the summary."
                                      : "Add your thoughts, questions or next steps…",
                                      text: Binding(get: { meetings.store.record(record.id)?.userNotes ?? record.userNotes ?? "" },
                                                    set: { meetings.store.edit(record.id, \.userNotes, text: $0) }),
                                      minimumHeight: isActive ? max(100, area.size.height - 68) : 96)
                        .id("myNotes")
                    }
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .task(id: jump) {
                    guard let target = jump else { return }
                    // The section may only just have been opened.
                    try? await Task.sleep(for: .milliseconds(50))
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(target, anchor: .top) }
                    jump = nil
                }
            }
        }
    }

    @ViewBuilder private var names: some View {
        let people = people
        if insights != nil, !people.estimated {
            VStack(alignment: .leading, spacing: 10) {
                SettingsFlow(spacing: 7) {
                    ForEach(people.rows, id: \.speakerId) { entry in
                        VoiceName(label: people.label(entry), name: entry.name, guess: people.guesses[entry.speakerId], boxed: true) { rename([entry.speakerId: $0]) }
                    }
                }
                .font(.system(size: 12, weight: .medium))
                GuessLine(people: people, check: { tab = .people }, onNames: rename)
            }
        }
    }

    @ViewBuilder private var timelineLinks: some View {
        if !isActive, let insights {
            HStack(spacing: 4) {
                if !insights.actionItems.isEmpty {
                    Button { jump = "actions" } label: { Label("Actions \(insights.actionItems.count)", systemImage: "checklist") }
                }
                if !insights.decisions.isEmpty {
                    Button { jump = "decisions" } label: { Label("Decisions \(insights.decisions.count)", systemImage: "flag") }
                }
            }
            .buttonStyle(.flow(.ghost, size: .small))
        }
    }

    /// The agent's short overview. The full text is what gets edited, and an edited summary shows as written.
    @ViewBuilder private var summary: some View {
        if let text = record.editedSummary ?? generated {
            VStack(alignment: .leading, spacing: 10) {
                if record.editedSummary == nil, !editingSummary, let insights, let overview = insights.overview {
                    SectionHeading(title: "Summary") {
                        Button("Edit") { editingSummary = true }.buttonStyle(.flow(.ghost, size: .small)).help("Edit the full summary text")
                    }
                    Text(emphasized(overview, insights.overviewHighlight)).font(.system(size: 15)).lineSpacing(4)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else {
                    MeetingEditor(title: "Summary", prompt: "Write a summary…",
                                  text: Binding(get: { text }, set: { meetings.store.edit(record.id, \.editedSummary, text: $0) }),
                                  minimumHeight: 36)
                }
                summaryTools
            }
        }
    }

    private func emphasized(_ text: String, _ highlight: String?) -> AttributedString {
        var result = AttributedString(text)
        if let highlight, let range = result.range(of: highlight) { result[range].inlinePresentationIntent = .stronglyEmphasized }
        return result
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
                    .help(insights.map { "\($0.generatedBy) · \($0.generatedAt.formatted(date: .abbreviated, time: .shortened))" } ?? "")
                if editingSummary { Button("Done") { editingSummary = false }.buttonStyle(.plain).foregroundStyle(FlowTheme.accent) }
            }
            Spacer()
            if record.hasSpeech {
                Button { regenerate() } label: { Label("Summarize again", systemImage: "arrow.clockwise") }
                    .buttonStyle(.flow(.ghost, size: .small)).disabled(meetings.isBusy || meetings.activeID != nil)
                    .help("Use the latest notes and transcript. Manual edits are kept until you choose the generated version.")
            }
        }.font(.system(size: 11.5))
    }

    @ViewBuilder private var references: some View {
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
