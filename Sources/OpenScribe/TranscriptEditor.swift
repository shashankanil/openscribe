import OpenScribeInsights
import SwiftUI

/// Freeze the displayed segment IDs when the sheet opens. Saving a passage must not
/// replace new text that streamed into the same presentation group in the meantime.
struct TranscriptEditor: View {
    @ObservedObject var meetings: MeetingController
    let meetingID: UUID
    let originals: [MeetingTranscriptPart]
    var turns: [SpeakerTurn] = []
    var name: (MeetingTranscriptPart) -> String
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [String: String] = [:]
    @State private var error: String?
    @State private var confirmRemoval = false

    private var changed: Bool {
        originals.contains { (drafts[$0.id] ?? $0.words.text) != $0.words.text }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit transcript").font(.system(size: 20, weight: .semibold))
            Text("Clear a section to remove it. The audio stays in the recording. Saving clears generated summaries and insights. Your notes and manual summary edits stay.")
                .font(.system(size: 12.5)).foregroundStyle(FlowTheme.inkMuted).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(originals) { part in
                        HStack {
                            Text(MeetingSegment.timestamp(part.words.start)).monospacedDigit()
                            Text(name(part)).foregroundStyle(FlowTheme.inkMuted)
                            Spacer()
                            Button("Clear") { drafts[part.id] = "" }.buttonStyle(.plain).foregroundStyle(FlowTheme.accent)
                        }.font(.system(size: 12, weight: .medium))
                        TextField("Removed from transcript", text: Binding(get: { drafts[part.id] ?? part.words.text },
                            set: { drafts[part.id] = $0 }), axis: .vertical)
                            .textFieldStyle(.plain).font(.system(size: 14)).lineSpacing(4).lineLimit(3...)
                            .padding(10).background(FlowTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel("Transcript at \(MeetingSegment.timestamp(part.words.start))")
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
                for part in originals { drafts[part.id] = "" }
                save()
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The original audio will remain available.") }
    }

    private func save() {
        do {
            try meetings.reviseTranscript(meetingID, originals: originals.map(\.segment), replacements: drafts, turns: turns)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct TranscriptReader: View {
    @ObservedObject var controller: AppController
    private var meetings: MeetingController { controller.meetings }
    @State private var teach = false
    let record: MeetingRecord
    var playingID: String?
    var play: ((MeetingSegment) -> Void)?
    /// Who spoke when and what to call them, when voices were separated.
    var turns: [SpeakerTurn] = []
    var names: [String: String] = [:]
    var outline: MeetingOutline?
    /// The discussion to open at.
    var startAt: MeetingInsights.Topic?
    @State private var search = ""
    @State private var source = "all"
    @State private var editing: PassageSelection?
    @State private var following = true
    @AppStorage("transcriptTextSize") private var textSize = 18

    private struct PassageSelection: Identifiable {
        let id = UUID()
        let parts: [MeetingTranscriptPart]
        /// The turns that made these parts; a summary can finish and change them while the editor is open.
        let turns: [SpeakerTurn]
    }

    private var active: Bool { meetings.activeID == record.id }
    private var passages: [MeetingTranscriptPassage] {
        MeetingTranscript.passages(record.segments, track: source == "all" ? nil : source, turns: turns,
                                   breaks: outline?.topics.map(\.start) ?? [])
            .filter { search.isEmpty || $0.text.localizedCaseInsensitiveContains(search) }
    }

    private struct LiveLine: Identifiable, Equatable {
        let id: URL
        let label: String
        let text: String
    }

    private var partials: [LiveLine] {
        guard active, search.isEmpty else { return [] }
        let live = meetings.streamingPartials
        // Once this meeting has shown speaker echo, the microphone's live line leaves out what the other side
        // is saying too, as its finished sections do.
        let echo = record.segments.contains { $0.track == "microphone" && $0.rawText != nil }
        let otherSide = echo ? (record.segments.filter { $0.track == "system" }.suffix(2).map(\.text)
            + live.filter { $0.key.deletingLastPathComponent().lastPathComponent == "system" }.map(\.value)).joined(separator: " ") : ""
        return live.keys.sorted { $0.path < $1.path }.compactMap { url in
            let track = url.deletingLastPathComponent().lastPathComponent
            guard source == "all" || source == track, var text = live[url], !text.isEmpty else { return nil }
            if echo, track == "microphone" {
                text = MeetingEcho.removeEcho(from: text, reference: otherSide)
                guard !text.isEmpty else { return nil }
            }
            return LiveLine(id: url, label: track == "microphone" ? record.microphoneLabel : record.systemLabel, text: text)
        }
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
                    Menu {
                        Picker("Text size", selection: $textSize) {
                            Text("Compact").tag(14)
                            Text("Standard").tag(18)
                            Text("Large").tag(22)
                            Text("Extra large").tag(28)
                        }
                    } label: { Image(systemName: "textformat.size") }
                    .flowMenuButton().help("Transcript text size").accessibilityLabel("Transcript text size")
                    if active {
                        FlowIconButton(symbol: following ? "arrow.down.to.line.circle.fill" : "arrow.down.to.line.circle",
                                       help: following ? "Pause auto-scroll" : "Follow live transcript",
                                       tint: following ? FlowTheme.accent : FlowTheme.inkMuted) { following.toggle() }
                    }
                }
            }
            if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button { teach = true } label: {
                    Label("Teach a correction for “\(search)”", systemImage: "character.book.closed")
                        .lineLimit(1).truncationMode(.middle)
                }.buttonStyle(.plain).foregroundStyle(FlowTheme.accent).font(.callout)
            }
            if active, let error = meetings.liveError {
                HStack {
                    Text(error).font(.callout).foregroundStyle(FlowTheme.warning).lineLimit(3).help(error)
                    Button("Retry") { meetings.retryLiveTranscription() }.buttonStyle(.flowSecondary)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if passages.isEmpty && live.isEmpty {
                            Text(emptyText).font(.system(size: 14)).foregroundStyle(FlowTheme.inkMuted)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                        }
                        ForEach(Array(passages.enumerated()), id: \.element.id) { index, passage in
                            let previous = index > 0 ? passages[index - 1] : nil
                            let topic = outline?.topic(at: passage.start)
                            let newTopic = topic != nil && topic?.id != previous.flatMap { outline?.topic(at: $0.start) }?.id
                            VStack(alignment: .leading, spacing: 10) {
                                if newTopic, let topic {
                                    Text(topic.title).font(.system(size: 15, weight: .semibold)).padding(.top, index > 0 ? 12 : 0)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                TranscriptRow(passage: passage, name: name(passage.voices, track: passage.track),
                                              showsName: newTopic || previous.map { name($0.voices, track: $0.track) } != name(passage.voices, track: passage.track), textSize: CGFloat(textSize),
                                              isPlaying: playingID == passage.id,
                                              play: play.flatMap { play in
                                                  passage.parts.first.map { part in
                                                      var from = part.segment
                                                      from.start = passage.start
                                                      return { play(from) }
                                                  }
                                              }) {
                                    editing = PassageSelection(parts: passage.parts, turns: turns)
                                }
                            }
                        }
                        ForEach(live) { line in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(spacing: 8) {
                                    FlowBadge(text: "Live", color: FlowTheme.recording, pulsing: !meetings.isPaused)
                                    Text(line.label).font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(FlowTheme.inkMuted)
                                }
                                words(line.text)
                            }
                            .padding(.leading, 12)
                            .overlay(alignment: .leading) { Capsule().fill(FlowTheme.recording).frame(width: 3) }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.bottom, 12)
                }
                .task {
                    if let startAt, let passage = passages.first(where: { outline?.topic(at: $0.start)?.id == startAt.id }) {
                        proxy.scrollTo(passage.id, anchor: .top)
                    }
                }
                .onChange(of: live.map(\.text) + [String(record.segments.count), String(following), source, search, String(textSize)], initial: true) { _, _ in
                    if active && following && search.isEmpty && editing == nil { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
        .sheet(isPresented: $teach) {
            CorrectionEditor(controller: controller, isPresented: $teach, heard: search)
        }
        .sheet(item: $editing) { selection in
            TranscriptEditor(meetings: meetings, meetingID: record.id, originals: selection.parts, turns: selection.turns) { name($0.words.voices, track: $0.segment.track) }
        }
    }

    private var emptyText: String {
        if !search.isEmpty || source != "all" { return "No matching passages. Try a different word or source." }
        if active {
            if meetings.isPaused { return "Recording paused." }
            if meetings.liveError != nil { return "Audio is still being recorded." }
            if record.liveTranscription != true { return "Live transcription is off for this meeting." }
            return meetings.liveProgress.isEmpty ? "Listening…" : meetings.liveProgress
        }
        return record.clearedTranscript ? "All text was removed. The audio is still available." : "Transcribe the recording to read it here."
    }

    private func name(_ voices: [String], track: String) -> String {
        let known = voices.compactMap { names[$0] }
        return known.isEmpty ? (track == "microphone" ? record.microphoneLabel : record.systemLabel) : known.joined(separator: ", ")
    }

    private func words(_ text: String) -> some View { TranscriptText(text: text, size: CGFloat(textSize)) }
}

private struct TranscriptText: View {
    let text: String
    let size: CGFloat
    var body: some View {
        Text(text).font(.system(size: size)).lineSpacing(size * 0.28)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TranscriptRow: View {
    let passage: MeetingTranscriptPassage
    let name: String
    let showsName: Bool
    let textSize: CGFloat
    let isPlaying: Bool
    /// Nil in the floating panel, where the time sits next to the name instead of in its own column.
    let play: (() -> Void)?
    let edit: () -> Void
    @State private var hovering = false

    var body: some View {
        let time = Text(MeetingSegment.timestamp(passage.start)).monospacedDigit()
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if let play {
                Button(action: play) { time.foregroundStyle(isPlaying || hovering ? FlowTheme.accent : FlowTheme.inkFaint).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help("Listen from here").accessibilityLabel("Listen from \(MeetingSegment.timestamp(passage.start))")
                    .frame(width: 52, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 4) {
                if showsName || play == nil {
                    HStack(spacing: 8) {
                        Text(name).fontWeight(.medium).lineLimit(1)
                        if play == nil { time }
                    }
                }
                TranscriptText(text: passage.text, size: textSize).foregroundStyle(FlowTheme.ink)
            }
            FlowIconButton(symbol: "pencil", help: "Edit or remove this passage", size: 24, action: edit).opacity(hovering ? 1 : 0.25)
        }
        .font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
        .onHover { hovering = $0 }
    }
}
