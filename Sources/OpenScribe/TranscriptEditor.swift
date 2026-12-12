import SwiftUI

/// Freeze the displayed segment IDs when the sheet opens. Saving a passage must not
/// replace new text that streamed into the same presentation group in the meantime.
struct TranscriptEditor: View {
    @ObservedObject var meetings: MeetingController
    let meetingID: UUID
    let originals: [MeetingSegment]
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [String: String] = [:]
    @State private var error: String?
    @State private var confirmRemoval = false

    private var changed: Bool {
        originals.contains { (drafts[$0.id] ?? $0.text) != $0.text }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit transcript").font(.system(size: 20, weight: .semibold))
            Text("Clear a section to remove it. The audio stays in the recording. Saving clears generated summaries and insights. Your notes and manual summary edits stay.")
                .font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(originals) { segment in
                        HStack {
                            Text(segment.timestamp).monospacedDigit()
                            Spacer()
                            Button("Clear") { drafts[segment.id] = "" }.buttonStyle(.plain).foregroundStyle(FlowTheme.accent)
                        }.font(.system(size: 12, weight: .medium))
                        TextField("Removed from transcript", text: Binding(get: { drafts[segment.id] ?? segment.text },
                            set: { drafts[segment.id] = $0 }), axis: .vertical)
                            .textFieldStyle(.plain).font(.system(size: 14)).lineSpacing(4).lineLimit(3...)
                            .padding(10).background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel("Transcript at \(segment.timestamp)")
                    }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(FlowTheme.warning) }
            HStack {
                Button("Remove passage", role: .destructive) { confirmRemoval = true }.buttonStyle(.flowGhost)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.flowSecondary)
                Button("Save") { save() }.keyboardShortcut("s", modifiers: .command).buttonStyle(.flowPrimary).disabled(!changed)
            }
        }
        .padding(22).frame(width: 440, height: 410)
        .background(FlowTheme.background).foregroundStyle(FlowTheme.ink)
        .alert("Remove this passage from the transcript?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) {
                for segment in originals { drafts[segment.id] = "" }
                save()
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The original audio will remain available.") }
    }

    private func save() {
        do {
            try meetings.reviseTranscript(meetingID, originals: originals, replacements: drafts)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct TranscriptReader: View {
    @ObservedObject var meetings: MeetingController
    let record: MeetingRecord
    var playingID: String?
    var play: ((MeetingSegment) -> Void)?
    @State private var search = ""
    @State private var source = "all"
    @State private var editing: PassageSelection?
    @State private var following = true

    private struct PassageSelection: Identifiable {
        let id = UUID()
        let segments: [MeetingSegment]
    }

    private var active: Bool { meetings.activeID == record.id }
    private var passages: [MeetingTranscriptPassage] {
        MeetingTranscript.passages(record.segments, track: source == "all" ? nil : source)
            .filter { search.isEmpty || $0.text.localizedCaseInsensitiveContains(search) }
    }

    private var partials: [String] {
        guard active, search.isEmpty else { return [] }
        return meetings.streamingPartials.keys.sorted { $0.path < $1.path }
            .filter { source == "all" || $0.deletingLastPathComponent().lastPathComponent == source }
            .compactMap { meetings.streamingPartials[$0] }.filter { !$0.isEmpty }
    }

    var body: some View {
        let passages = passages
        let live = partials
        VStack(alignment: .leading, spacing: 12) {
            if !record.segments.isEmpty || active {
                HStack(spacing: 6) {
                    FlowSearchField(text: $search, prompt: "Search transcript")
                    if record.includesMicrophone && record.includesSystemAudio {
                        Menu {
                            Picker("Source", selection: $source) {
                                Text("All audio").tag("all")
                                Text(record.microphoneLabel).tag("microphone")
                                Text(record.systemLabel).tag("system")
                            }
                        } label: { Image(systemName: source == "all" ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill") }
                        .flowMenuButton().help("Filter by audio source")
                    }
                    if active {
                        FlowIconButton(symbol: following ? "arrow.down.to.line.circle.fill" : "arrow.down.to.line.circle",
                                       help: following ? "Pause auto-scroll" : "Follow live transcript",
                                       tint: following ? FlowTheme.accent : FlowTheme.inkMuted) { following.toggle() }
                    }
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if passages.isEmpty && live.isEmpty {
                            Text(emptyText).font(.system(size: 14)).foregroundStyle(FlowTheme.inkMuted)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                        }
                        ForEach(passages) { passage in row(passage) }
                        if !live.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                FlowBadge(text: "Live", color: FlowTheme.recording, pulsing: true)
                                ForEach(Array(live.enumerated()), id: \.offset) { _, text in
                                    Text(text).font(.system(size: 14)).foregroundStyle(FlowTheme.inkMuted).textSelection(.enabled)
                                }
                                Text("Edit this section once it settles.").font(.caption).foregroundStyle(FlowTheme.inkMuted)
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.bottom, 12)
                }
                .onChange(of: live + [String(record.segments.count), String(following)], initial: true) { _, _ in
                    if active && following && search.isEmpty && editing == nil { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
        .sheet(item: $editing) { selection in
            TranscriptEditor(meetings: meetings, meetingID: record.id, originals: selection.segments)
        }
    }

    private var emptyText: String {
        if !search.isEmpty || source != "all" { return "No matching passages. Try a different word or source." }
        if active { return record.liveTranscription == true ? "Listening… You can edit each section as it finishes." : "The transcript will be created when you stop." }
        return record.clearedTranscript ? "All text was removed. The audio is still available." : "Transcribe the recording to read it here."
    }

    private func row(_ passage: MeetingTranscriptPassage) -> some View {
        let mic = passage.track == "microphone"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(mic ? record.microphoneLabel : record.systemLabel)
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(mic ? FlowTheme.accent : FlowTheme.success)
                if let play, let first = record.segments.first(where: { $0.id == passage.id }) {
                    Button { play(first) } label: {
                        Label(first.timestamp, systemImage: playingID == first.id ? "stop.fill" : "play.fill")
                    }.buttonStyle(.plain).help("Listen from here")
                } else { Text(MeetingSegment.timestamp(passage.start)) }
                Spacer(minLength: 0)
                FlowIconButton(symbol: "pencil", help: "Edit or remove this passage", size: 24) {
                    let ids = Set(passage.segmentIDs)
                    editing = PassageSelection(segments: record.segments.filter { ids.contains($0.id) })
                }
            }.font(.system(size: 11)).monospacedDigit().foregroundStyle(FlowTheme.inkMuted)
            Text(passage.text).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
