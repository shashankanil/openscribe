import Foundation
import OpenScribeInsights

/// What one voice said within a section. The whole section when voices weren't separated.
struct MeetingTranscriptPart: Identifiable, Equatable {
    let segment: MeetingSegment
    let words: SpokenWords.Part
    var id: String { words.range.lowerBound == 0 ? segment.id : "\(segment.id)#\(words.range.lowerBound)" }
}

/// Presentation groups are independent of the durable upload boundaries.
/// Source audio remains addressable for citations and recovery.
struct MeetingTranscriptPassage: Identifiable, Equatable {
    let id: String
    let start: TimeInterval
    let track: String
    var text: String
    var parts: [MeetingTranscriptPart]
    /// Several when a section has more than one voice and no word times to divide it by.
    var voices: [String]
    var segmentIDs: [String] { parts.map(\.segment.id) }
}

enum MeetingTranscript {
    static func parts(_ segment: MeetingSegment, turns: [SpeakerTurn]) -> [MeetingTranscriptPart] {
        SpokenWords.parts(segment.text.trimmingCharacters(in: .whitespacesAndNewlines), start: segment.start, end: segment.start + segment.duration,
                          starts: segment.textStarts?.map { $0 + segment.start }, saved: segment.savedParts, turns: turns.filter { $0.track == segment.track })
            .map { MeetingTranscriptPart(segment: segment, words: $0) }
    }

    /// The section as the agent reads it: the same voices as on screen, one entry per part, all citing the same section.
    static func entries(_ segment: MeetingSegment, turns: [SpeakerTurn]) -> [InsightsTranscript.Entry] {
        let parts = parts(segment, turns: turns)
        return parts.indices.map { index in
            let words = parts[index].words
            return InsightsTranscript.Entry(id: segment.id, start: words.start, end: end(of: index, in: parts), track: segment.track,
                                            speakerId: words.voices.count == 1 ? words.voices[0] : nil, voices: words.voices, text: words.text)
        }
    }

    private static func end(of index: Int, in parts: [MeetingTranscriptPart]) -> Double {
        index + 1 < parts.count ? parts[index + 1].words.start : parts[index].segment.start + parts[index].segment.duration
    }

    /// The section with new text for its parts, or nil when none changed. `drafts` holds the new text by part id.
    static func edited(_ original: MeetingSegment, drafts: [String: String], turns: [SpeakerTurn]) -> MeetingSegment? {
        let parts = parts(original, turns: turns)
        guard parts.contains(where: { drafts[$0.id] ?? $0.words.text != $0.words.text }) else { return nil }
        var edited = original
        edited.rawText = nil
        edited.text = drafts[original.id] ?? original.text
        let heard = SpokenWords.words(original.text), times = original.textStarts
        guard let times, times.count == heard.count, parts.allSatisfy({ $0.words.voices.count == 1 }) else {
            edited.savedParts = nil
            edited.wordStarts = times.flatMap { SpokenWords.starts(for: edited.text, heard: heard, at: $0, matching: 0) }
            return edited
        }
        var words: [String] = [], starts: [Double] = [], saved: [SpokenWords.Saved] = [], removed = original.removedAudio ?? []
        for (index, part) in parts.enumerated() {
            let new = SpokenWords.words(drafts[part.id] ?? part.words.text), range = part.words.range
            guard !new.isEmpty else {
                removed.append(part.words.start - original.start...max(part.words.start, end(of: index, in: parts)) - original.start)
                continue
            }
            saved.append(.init(word: words.count, voice: part.words.voices[0], start: part.words.start - original.start))
            words += new
            // New words stay within the part's time.
            starts += SpokenWords.starts(for: new.joined(separator: " "), heard: Array(heard[range]), at: Array(times[range]), matching: 0) ?? []
        }
        if parts.count > 1 { edited.text = words.joined(separator: " ") }
        edited.wordStarts = starts
        edited.savedParts = saved
        edited.removedAudio = removed.isEmpty ? nil : removed
        return edited
    }

    /// - Parameters:
    ///   - turns: who spoke when, if known. A passage then holds one voice.
    ///   - breaks: times where a new passage starts, such as the start of each discussion.
    static func passages(_ segments: [MeetingSegment], track: String? = nil, turns: [SpeakerTurn] = [], breaks: [Double] = []) -> [MeetingTranscriptPassage] {
        let sorted = segments.filter { track == nil || $0.track == track }
            .sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        // Combine each source's contiguous audio, even when the other source has matching upload times.
        var passages: [MeetingTranscriptPassage] = []
        var ends: [String: TimeInterval] = [:]
        var lastByTrack: [String: Int] = [:]
        for segment in sorted {
            for part in parts(segment, turns: turns) {
                let start = part.words.start
                // Within a section, one voice follows another without a gap.
                let end = part.words.range.lowerBound == 0 ? ends[segment.track] : start
                if let index = lastByTrack[segment.track], let end,
                   start - end <= 3, start - passages[index].start < 90,
                   part.words.voices == passages[index].voices,
                   !breaks.contains(where: { $0 > passages[index].start && $0 <= start }) {
                    passages[index].text += " " + part.words.text
                    passages[index].parts.append(part)
                } else {
                    lastByTrack[segment.track] = passages.count
                    passages.append(.init(id: part.id, start: start, track: segment.track, text: part.words.text, parts: [part], voices: part.words.voices))
                }
                ends[segment.track] = segment.start + segment.duration
            }
        }
        return passages.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
    }
}
