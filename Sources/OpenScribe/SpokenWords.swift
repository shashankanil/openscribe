import Foundation
import NaturalLanguage
import OpenScribeInsights
import os

/// Puts a transcript section's words under the voices that said them. A section is a fixed stretch of
/// audio, so several people can speak in it.
enum SpokenWords {
    /// Words of one section said by one voice. `voices` holds several when the section can't be divided.
    struct Part: Equatable, Sendable {
        var voices: [String]
        /// Which of the section's words these are.
        var range: Range<Int>
        var start: Double
        var text: String
    }

    /// A part of an edited section: its first word, who said it and where its audio starts, in seconds from the
    /// section's start. Working these out again from corrected words could give another voice or miss some audio.
    struct Saved: Codable, Equatable, Sendable {
        var word: Int
        var voice: String
        var start: Double
    }

    static func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

    /// - Parameters:
    ///   - starts: when each word of `text` was said, in meeting time. Ignored unless there is one per word.
    ///   - saved: the parts the user saw when they edited the section. Nil divides it by sentence.
    ///   - turns: who spoke when on this section's track.
    static func parts(_ text: String, start: Double, end: Double, starts: [Double]?, saved: [Saved]? = nil, turns: [SpeakerTurn]) -> [Part] {
        let words = words(text)
        guard !words.isEmpty else { return [] }
        let heard = turns.filter { $0.end > start && $0.start < end }.sorted { $0.start < $1.start }
        var voices: [String] = []
        for turn in heard where !voices.contains(turn.speakerId) { voices.append(turn.speakerId) }
        guard voices.count > 1, let starts, starts.count == words.count, let breaks = saved?.map(\.word) ?? sentences(text) else {
            return [Part(voices: voices, range: words.indices, start: start, text: text)]
        }
        var parts: [Part] = []
        for sentence in ranges(breaks, count: words.count) {
            // One voice per sentence: a voice change is heard a little early or late, rarely mid-sentence.
            let known = saved?.first { $0.word == sentence.lowerBound && voices.contains($0.voice) }
            guard let voice = known?.voice ?? mostHeard(during: sentence, starts: starts, end: end, turns: heard, previous: parts.last?.voices.first) else { continue }
            if parts.last?.voices == [voice] {
                parts[parts.count - 1].range = parts[parts.count - 1].range.lowerBound..<sentence.upperBound
            } else {
                parts.append(Part(voices: [voice], range: sentence, start: known.map { start + $0.start } ?? (parts.isEmpty ? start : starts[sentence.lowerBound]), text: ""))
            }
        }
        for index in parts.indices { parts[index].text = words[parts[index].range].joined(separator: " ") }
        return parts
    }

    /// Gives corrected text the times of the words it was corrected from. Nil when too little of it matches.
    static func starts(for text: String, heard: [String], at times: [Double], matching: Double = 0.5) -> [Double]? {
        let words = words(text)
        guard !words.isEmpty, !heard.isEmpty, heard.count == times.count else { return nil }
        let difference = words.map(key).difference(from: heard.map(key))
        var added = Set<Int>(), removed = Set<Int>()
        for change in difference {
            switch change {
            case .insert(let offset, _, _): added.insert(offset)
            case .remove(let offset, _, _): removed.insert(offset)
            }
        }
        guard Double(words.count - added.count) >= Double(words.count) * matching else { return nil }
        var old = 0
        return words.indices.map { index in
            if added.contains(index) {
                let time = times[min(old, times.count - 1)]
                if removed.contains(old) { old += 1 }
                return time
            }
            while removed.contains(old) { old += 1 }
            defer { old += 1 }
            return times[min(old, times.count - 1)]
        }
    }

    private static func key(_ word: String) -> String {
        let letters = word.lowercased().filter { $0.isLetter || $0.isNumber }
        return letters.isEmpty ? word : letters
    }

    /// Shared because making one is slow, and locked because it isn't thread safe.
    private static let tokenizer = OSAllocatedUnfairLock(uncheckedState: NLTokenizer(unit: .sentence))

    /// The first word of each sentence. Nil without punctuation: there may be several, so one voice can't be chosen for all of it.
    private static func sentences(_ text: String) -> [Int]? {
        let found = tokenizer.withLock {
            $0.string = text
            return $0.tokens(for: text.startIndex..<text.endIndex)
        }
        guard found.count > 1 || text.last.map({ ".?!।…".contains($0) }) == true else { return nil }
        let words = text.split(whereSeparator: \.isWhitespace)
        return found.compactMap { sentence in words.firstIndex { $0.startIndex >= sentence.lowerBound } }
    }

    private static func ranges(_ breaks: [Int], count: Int) -> [Range<Int>] {
        let starts = Set(breaks + [0]).filter { $0 >= 0 && $0 < count }.sorted()
        return zip(starts, starts.dropFirst() + [count]).map { $0..<$1 }
    }

    /// The voice heard most while these words were said. A tie goes to whoever was speaking, or else always to the same voice.
    private static func mostHeard(during words: Range<Int>, starts: [Double], end: Double, turns: [SpeakerTurn], previous: String?) -> String? {
        var votes: [String: Double] = [:]
        for index in words {
            // A word lasts until the next one, but at most a second.
            let from = starts[index], next = index + 1 < starts.count ? starts[index + 1] : end
            for (voice, share) in shares(from: from, to: max(min(next, from + 1), from + 0.05), turns: turns) { votes[voice, default: 0] += share }
        }
        let most = votes.values.max(), tied = votes.keys.filter { votes[$0] == most }
        return tied.first { $0 == previous } ?? tied.min()
    }

    /// How long each voice speaks between two times, or the nearest voice when nobody does.
    private static func shares(from: Double, to: Double, turns: [SpeakerTurn]) -> [(String, Double)] {
        let overlapping = turns.filter { $0.end > from && $0.start < to }
        if overlapping.isEmpty {
            func distance(_ turn: SpeakerTurn) -> Double { max(turn.start - to, from - turn.end) }
            return turns.min { distance($0) < distance($1) }.map { [($0.speakerId, 0.01)] } ?? []
        }
        return overlapping.map { ($0.speakerId, min($0.end, to) - max($0.start, from)) }
    }
}
