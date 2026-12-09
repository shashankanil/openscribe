import Foundation

/// Removes the other side of the call from the microphone transcript.
///
/// Without headphones the Mac's microphone also hears the speakers, so what the other people say is
/// transcribed twice: once from system audio (where it belongs) and again, as an echo, from the
/// microphone. System audio never contains the user's own voice, so it is the reference: word runs in a
/// microphone section that repeat what system audio captured at the same time are removed from the
/// microphone section. A section that was nothing but echo ends up empty and drops out of the transcript.
///
/// Matching words alone aren't proof: people repeat each other ("by the end of next week?" "Sure, by the
/// end of next week"), and with headphones there is no echo at all. So a section is only cleaned when the
/// conversation around it shows real echo: most of what the other side said nearby reappears on the
/// microphone. Short remarks ("Thank you", "Bye bye") are never touched.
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
    /// The stretch of conversation, either side of a section, that decides whether the speakers echo.
    static let evidenceWindow: TimeInterval = 90
    /// Share of the other side's word runs nearby that must reappear on the microphone. Speaker echo
    /// reproduces most of it (recognized a little differently); repeating someone back reproduces little.
    static let evidenceThreshold = 0.4
    /// Below this many word runs from the other side there isn't enough to judge, so nothing is removed.
    static let evidenceMinimum = 12

    static func clean(_ segments: [MeetingSegment]) -> [MeetingSegment] {
        let system = segments.filter { $0.track == "system" && !$0.text.isEmpty }.sorted { $0.start < $1.start }
        let microphone = segments.filter { $0.track == "microphone" }
        func near(_ segment: MeetingSegment, _ list: [MeetingSegment], within margin: TimeInterval) -> [MeetingSegment] {
            list.filter { $0.start < segment.start + segment.duration + margin && $0.start + $0.duration > segment.start - margin }
        }
        return segments.map { segment in
            guard segment.track == "microphone" else { return segment }
            var cleaned = segment
            let original = segment.rawText ?? segment.text
            let echoes = echoShare(system: near(segment, system, within: evidenceWindow).map(\.text),
                                   microphone: near(segment, microphone, within: evidenceWindow).map { $0.rawText ?? $0.text })
            guard echoes else {
                cleaned.text = original
                cleaned.rawText = nil
                return cleaned
            }
            let nearby = near(segment, system, within: slack)
            let result = removeEcho(from: original, reference: nearby.map(\.text).joined(separator: " "))
            cleaned.text = result
            cleaned.rawText = result == original ? nil : original
            return cleaned
        }
    }

    /// Whether the microphone reproduces most of what the other side said: the mark of speaker echo.
    static func echoShare(system: [String], microphone: [String]) -> Bool {
        func runs(_ texts: [String]) -> Set<[String]> {
            var result = Set<[String]>()
            for text in texts {
                let keys = text.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }.filter { !$0.isEmpty }
                guard keys.count >= minimumRun else { continue }
                for start in 0...(keys.count - minimumRun) { result.insert(Array(keys[start..<(start + minimumRun)])) }
            }
            return result
        }
        let reference = runs(system)
        guard reference.count >= evidenceMinimum else { return false }
        return Double(reference.intersection(runs(microphone)).count) / Double(reference.count) >= evidenceThreshold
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

        // Short remarks ("Thank you", "Bye bye") are what both sides say all the time; leave them be.
        if sequence.count >= minimumRun {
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

    /// Case and punctuation differ between two recognitions of the same words. Combining marks stay:
    /// in Hindi, Kannada and other Indic scripts the vowel signs are what tell words apart.
    static func normalize(_ word: String) -> String {
        let kept = CharacterSet.alphanumerics.union(.nonBaseCharacters)
        return word.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .unicodeScalars.filter { kept.contains($0) }
            .map(String.init).joined()
    }
}
