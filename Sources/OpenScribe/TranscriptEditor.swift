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
    @ObservedObject var controller: AppController
    private var meetings: MeetingController { controller.meetings }
    @State private var teach = false
    let record: MeetingRecord
    var playingID: String?
    var play: ((MeetingSegment) -> Void)?
    @State private var search = ""
    @State private var source = "all"
    @State private var editing: PassageSelection?
    @State private var following = true
    @AppStorage("transcriptTextSize") private var textSize = 18

    private struct PassageSelection: Identifiable {
        let id = UUID()
        let segments: [MeetingSegment]
    }

    private var active: Bool { meetings.activeID == record.id }
    private var passages: [MeetingTranscriptPassage] {
        MeetingTranscript.passages(record.segments, track: source == "all" ? nil : source)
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
                        ForEach(passages) { passage in row(passage) }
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
                .onChange(of: live.map(\.text) + [String(record.segments.count), String(following), source, search, String(textSize)], initial: true) { _, _ in
                    if active && following && search.isEmpty && editing == nil { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
        .sheet(isPresented: $teach) {
            CorrectionEditor(controller: controller, isPresented: $teach, heard: search)
        }
        .sheet(item: $editing) { selection in
            TranscriptEditor(meetings: meetings, meetingID: record.id, originals: selection.segments)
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
            words(passage.text)
        }
    }

    private func words(_ text: String) -> some View {
        Text(text).font(.system(size: CGFloat(textSize))).lineSpacing(CGFloat(textSize) * 0.28)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
