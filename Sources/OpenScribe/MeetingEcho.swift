import Foundation

/// Removes the other side of the call from the microphone transcript.
///
/// Without headphones the Mac's microphone also hears the speakers, so what the other people say is
/// transcribed twice: once from system audio (where it belongs) and again, as an echo, from the
/// microphone. System audio never contains the user's own voice, so it is the reference: word runs in a
/// microphone section that repeat what system audio captured at the same time are removed from the
/// microphone section. A section that was nothing but echo ends up empty and drops out of the transcript.
///
/// The microphone's original text is kept in `rawText`, so cleaning is repeatable as more sections
/// arrive and nothing the recognizer heard is lost.
enum MeetingEcho {
    /// System audio within this many seconds of a microphone section can be its echo. Sections are cut
    /// independently per track, so their boundaries don't line up.
    static let slack: TimeInterval = 2
    /// Words in a row that must match before a run counts as echo; short common phrases ("I think so")
    /// are said by both sides all the time.
    static let minimumRun = 4

    static func clean(_ segments: [MeetingSegment]) -> [MeetingSegment] {
        let system = segments.filter { $0.track == "system" && !$0.text.isEmpty }.sorted { $0.start < $1.start }
        return segments.map { segment in
            guard segment.track == "microphone" else { return segment }
            var cleaned = segment
            let original = segment.rawText ?? segment.text
            let nearby = system.filter { $0.start < segment.start + segment.duration + slack && $0.start + $0.duration > segment.start - slack }
            let result = removeEcho(from: original, reference: nearby.map(\.text).joined(separator: " "))
            cleaned.text = result
            cleaned.rawText = result == original ? nil : original
            return cleaned
        }
    }

    /// `text` without the word runs it shares with `reference`.
    static func removeEcho(from text: String, reference: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let keys = words.map(normalize)
        let referenceKeys = reference.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }.filter { !$0.isEmpty }
        guard !words.isEmpty, referenceKeys.count >= 2 else { return text }

        // Positions of real words (punctuation-only tokens ride along with their neighbours).
        let positions = keys.indices.filter { !keys[$0].isEmpty }
        let sequence = positions.map { keys[$0] }
        var echoed = [Bool](repeating: false, count: sequence.count)

        if sequence.count < minimumRun {
            // A short remark counts as echo only when all of it appears, in order, in system audio.
            if sequence.count >= 2, contains(referenceKeys, run: sequence) { echoed = echoed.map { _ in true } }
        } else {
            var grams = Set<[String]>()
            if referenceKeys.count >= minimumRun {
                for start in 0...(referenceKeys.count - minimumRun) { grams.insert(Array(referenceKeys[start..<(start + minimumRun)])) }
            }
            for start in 0...(sequence.count - minimumRun) where grams.contains(Array(sequence[start..<(start + minimumRun)])) {
                for index in start..<(start + minimumRun) { echoed[index] = true }
            }
            // A word or two the recognizer heard differently between two echoed runs is echo too.
            var index = 0
            while index < echoed.count {
                guard !echoed[index] else { index += 1; continue }
                var end = index
                while end < echoed.count, !echoed[end] { end += 1 }
                if index > 0, end < echoed.count, end - index <= 2 { for gap in index..<end { echoed[gap] = true } }
                index = end
            }
        }

        let echoCount = echoed.filter { $0 }.count
        guard echoCount > 0 else { return text }
        let remaining = sequence.count - echoCount
        // Two stray words left around a long echo are recognizer noise, not something the user said.
        if remaining == 0 || (remaining < 3 && echoCount >= 8) { return "" }

        var keep = [Bool](repeating: true, count: words.count)
        for (offset, position) in positions.enumerated() where echoed[offset] { keep[position] = false }
        // Drop punctuation-only tokens left stranded next to removed words.
        for index in words.indices where keys[index].isEmpty {
            let before = positions.last { $0 < index }.map { keep[$0] } ?? false
            let after = positions.first { $0 > index }.map { keep[$0] } ?? false
            keep[index] = before || after
        }
        return words.indices.filter { keep[$0] }.map { words[$0] }.joined(separator: " ")
    }

    private static func contains(_ haystack: [String], run: [String]) -> Bool {
        guard haystack.count >= run.count else { return false }
        return (0...(haystack.count - run.count)).contains { Array(haystack[$0..<($0 + run.count)]) == run }
    }

    /// Case, accents and punctuation differ between two recognitions of the same words.
    static func normalize(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }
}
