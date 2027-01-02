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
/// end of next week"), and with headphones there is no echo at all. When the recorded audio shows the
/// microphone hearing the speakers (`SpeakerBleed`), everything the other side said nearby that reappears
/// is echo, even a short question. Without that, a section is only cleaned when the conversation around it
/// shows real echo: a good share of what the other side said nearby reappears on the microphone. Short
/// remarks ("Thank you", "Bye bye") are never touched.
///
/// The microphone's original text is kept in `rawText`, so cleaning is repeatable as more sections
/// arrive and nothing the recognizer heard is lost.
enum MeetingEcho {
    /// Raised when cleaning improves, so meetings cleaned by an earlier version are cleaned once more.
    static let revision = 1
    /// System audio within this many seconds of a microphone section can be its echo. Sections are cut
    /// independently per track, so their boundaries don't line up.
    static let slack: TimeInterval = 2
    /// Words in a row that must match before a run counts as echo; short common phrases ("I think so")
    /// are said by both sides all the time.
    static let minimumRun = 4
    /// The stretch of conversation, either side of a section, that decides whether the speakers echo.
    static let evidenceWindow: TimeInterval = 90
    /// Share of the other side's word runs nearby that must reappear on the microphone. The two tracks
    /// are recognized independently, one through room speakers, so even real echo disagrees on a word in
    /// five and keeps only about (4/5)^4 ≈ 40% of its 4-word runs; a repeat-back amid a conversation
    /// keeps a few percent.
    static let evidenceThreshold = 0.2
    /// Runs of the other side's speech that must reappear on the microphone nearby before the threshold
    /// applies: one repeated question (a few runs) must not look like echo, while a short meeting on
    /// speakers reproduces dozens.
    static let evidenceMinimum = 12
    /// Runs of the other side's speech from a section's own time that the section must reproduce (about
    /// nine words): echo of fifteen seconds of talk reproduces many, repeating a phrase back only a few.
    /// The window can show echo while this section has none, e.g. after switching to headphones.
    static let localMinimum = 6
    /// And at least this share of what the other side said during the section's own time (each system
    /// section weighted by how much of it overlaps). Real echo reproduces ~40% even with one word in five
    /// heard differently; repeating a sentence back reproduces a fraction of a fifteen-second turn.
    static let localShare = 0.3
    /// Runs the other side must have spoken during a section (about five seconds of talk) before it is
    /// cleaned on text alone: repeating back a short remark reproduces nearly all of it, so a short turn
    /// proves nothing unless the audio shows the microphone hearing the speakers.
    static let localSpeechMinimum = 12.0
    /// Runs a section must share with the other side's nearby speech when the microphone audibly hears the
    /// speakers (five words in a row): below that, a common phrase said by both is as likely as echo.
    static let audibleMinimum = 2
    /// Unmatched words between two echoed runs that are still echo, heard differently by the two tracks.
    static let bridgedGap = 3

    /// Cleans the microphone sections. With `around`, only sections whose result that newly transcribed
    /// section can change are recomputed; the rest are returned as they are. `bleed` gives a microphone
    /// section's `SpeakerBleed` score when its audio could be measured.
    static func clean(_ segments: [MeetingSegment], around changed: MeetingSegment? = nil,
                      bleed: (MeetingSegment) -> Double? = { _ in nil }) -> [MeetingSegment] {
        let runs = Dictionary(segments.map { ($0.id, wordRuns(keys(for: $0.rawText ?? $0.text))) }, uniquingKeysWith: { first, _ in first })
        let system = segments.filter { $0.track == "system" && !$0.text.isEmpty }
        let microphone = segments.filter { $0.track == "microphone" }
        // The person rewrote or removed these sections of the other side. Their words no longer serve
        // as a reference, so recomputing nearby microphone sections could bring back echo of text the
        // person deliberately removed. Near them, cleaning may only remove more, never restore.
        let editedSystem = segments.filter { $0.track == "system" && $0.edited == true }
        func near(_ segment: MeetingSegment, _ list: [MeetingSegment], within margin: TimeInterval) -> [MeetingSegment] {
            list.filter { $0.start < segment.start + segment.duration + margin && $0.start + $0.duration > segment.start - margin }
        }
        let reach = evidenceWindow + slack + (changed?.duration ?? 0)
        return segments.map { segment in
            guard segment.track == "microphone", segment.edited != true else { return segment }
            if let changed, segment.id != changed.id,
               segment.start > changed.start + changed.duration + reach || segment.start + segment.duration < changed.start - reach {
                return segment
            }
            let frozen = !near(segment, editedSystem, within: evidenceWindow).isEmpty
            var cleaned = segment
            // Use only the visible text near a manual edit. Even a shorter result computed from
            // rawText could reintroduce words from a removed turn.
            let original = frozen ? segment.text : segment.rawText ?? segment.text
            let reference = near(segment, system, within: evidenceWindow).reduce(into: Set<[String]>()) { $0.formUnion(runs[$1.id] ?? []) }
            let heard = near(segment, microphone, within: evidenceWindow).reduce(into: Set<[String]>()) { $0.formUnion(runs[$1.id] ?? []) }
            let nearby = near(segment, system, within: slack).sorted { $0.start < $1.start }
            let local = nearby.reduce(into: Set<[String]>()) { $0.formUnion(runs[$1.id] ?? []) }
            let own = runs[segment.id] ?? []
            let matched = local.intersection(own).count
            var expected = 0.0
            var covered: TimeInterval = 0
            for other in system where other.duration > 0 {
                let overlap = min(segment.start + segment.duration, other.start + other.duration) - max(segment.start, other.start)
                guard overlap > 0 else { continue }
                expected += Double(runs[other.id]?.count ?? 0) * min(1, overlap / other.duration)
                covered += overlap
            }
            // When their speech covers only part of this section (it overlaps the tail of their turn), a
            // reply can repeat words from outside the overlap; judge against the whole turn nearby instead.
            if covered > 0, covered < segment.duration {
                expected = min(Double(local.count), expected * segment.duration / covered)
            }
            let echoed = (bleed(segment) ?? 0) >= SpeakerBleed.audible
                ? matched >= audibleMinimum
                : echoes(reference: reference, heard: heard) && matched >= localMinimum
                    && expected >= localSpeechMinimum && Double(matched) / expected >= localShare
            guard echoed else {
                cleaned.text = original
                if frozen { cleaned.wordStarts = segment.textStarts }
                cleaned.rawText = nil
                return cleaned
            }
            let result = removeEcho(from: original, reference: nearby.map(\.text).joined(separator: " "))
            cleaned.text = result
            cleaned.rawText = frozen || result == original ? nil : original
            if frozen { cleaned.wordStarts = SpokenWords.starts(for: result, heard: SpokenWords.words(original), at: segment.textStarts ?? [], matching: 0) }
            return cleaned
        }
    }

    /// Whether the microphone reproduces enough of what the other side said: the mark of speaker echo.
    static func echoes(reference: Set<[String]>, heard: Set<[String]>) -> Bool {
        let shared = reference.intersection(heard).count
        return shared >= evidenceMinimum && Double(shared) / Double(reference.count) >= evidenceThreshold
    }

    /// `text` without the word runs it shares with `reference`.
    static func removeEcho(from text: String, reference: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let keys = words.map(normalize)
        let grams = wordRuns(Self.keys(for: reference))
        guard !words.isEmpty, !grams.isEmpty else { return text }

        // Positions of real words (punctuation-only tokens ride along with their neighbours).
        let positions = keys.indices.filter { !keys[$0].isEmpty }
        let sequence = positions.map { keys[$0] }
        // Short remarks ("Thank you", "Bye bye") are what both sides say all the time; leave them be.
        guard sequence.count >= minimumRun else { return text }
        var echoed = [Bool](repeating: false, count: sequence.count)
        for start in 0...(sequence.count - minimumRun) where grams.contains(Array(sequence[start..<(start + minimumRun)])) {
            for index in start..<(start + minimumRun) { echoed[index] = true }
        }
        // Grow echoed runs over a word the two recognitions heard differently: a run next to confirmed
        // echo that matches on three of its four words is echo too. This reaches the edges of a section,
        // which bridging (below) can't. Never on its own, so a user's "I think so, but…" isn't touched,
        // and only when the run confirms a new word besides the mismatch: otherwise the first word of a
        // reply right after the echo ("No, …") would always match the masked slot.
        let loose = Set(grams.flatMap { gram in (0..<minimumRun).map { masked(gram, at: $0) } })
        var grew = true
        while grew {
            grew = false
            for start in 0...(sequence.count - minimumRun) {
                let span = start..<(start + minimumRun)
                guard span.contains(where: { echoed[$0] }), span.contains(where: { !echoed[$0] }) else { continue }
                let gram = Array(sequence[span])
                if (0..<minimumRun).contains(where: { slot in
                    loose.contains(masked(gram, at: slot)) && span.contains { !echoed[$0] && $0 != start + slot }
                }) {
                    for index in span { echoed[index] = true }
                    grew = true
                }
            }
        }
        // A few words the two recognitions heard differently between echoed runs are echo too.
        var index = 0
        while index < echoed.count {
            guard !echoed[index] else { index += 1; continue }
            var end = index
            while end < echoed.count, !echoed[end] { end += 1 }
            if index > 0, end < echoed.count, end - index <= bridgedGap {
                // Unless the other side said the words either side of the gap back to back: then the gap
                // was inserted, the user talking over them ("…on Friday, no, Thursday, if QA signs off…").
                // A misheard word replaces one of theirs, so that junction never matches and is bridged.
                let lead = max(0, index - minimumRun + 1)
                let joined = Array(sequence[lead..<index]) + Array(sequence[end..<min(sequence.count, end + minimumRun - 1)])
                let left = index - lead
                let inserted = joined.count >= minimumRun && (0...(joined.count - minimumRun)).contains { start in
                    start < left && start + minimumRun > left && grams.contains(Array(joined[start..<(start + minimumRun)]))
                }
                // The echo word next to the gap may itself be misheard: try it as a stand-in for the
                // other side's word on either side of the junction.
                func junction(_ left: Int, _ right: Int, standIn: Int) -> Bool {
                    let lead = max(0, left - minimumRun + 1)
                    let joined = Array(sequence[lead..<left]) + Array(sequence[right..<min(sequence.count, right + minimumRun - 1)])
                    let split = left - lead
                    guard joined.count >= minimumRun else { return false }
                    let position = standIn < left ? standIn - lead : split + (standIn - right)
                    return (0...(joined.count - minimumRun)).contains { start in
                        // The run covers the stand-in and a real word on each side of the junction: the
                        // stand-in plus three words of a run is always in `loose` and would prove nothing.
                        guard start < min(split, position), start + minimumRun > max(split, position + 1) else { return false }
                        return loose.contains(masked(Array(joined[start..<(start + minimumRun)]), at: position - start))
                    }
                }
                let insertedNextToMishearing = end - index >= 2
                    && (junction(index + 1, end, standIn: index) || junction(index, end - 1, standIn: end - 1))
                if !inserted && !insertedNextToMishearing { for gap in index..<end { echoed[gap] = true } }
            }
            index = end
        }

        guard echoed.contains(true) else { return text }
        // Whatever isn't matched stays, even a lone word: a stray echo fragment is cosmetic, a lost
        // "No." changes the meaning.
        if !echoed.contains(false) { return "" }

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

    private static func masked(_ gram: [String], at position: Int) -> [String] {
        var gram = gram
        gram[position] = "\u{0}"
        return gram
    }

    private static func keys(for text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }.filter { !$0.isEmpty }
    }

    private static func wordRuns(_ keys: [String]) -> Set<[String]> {
        guard keys.count >= minimumRun else { return [] }
        return Set((0...(keys.count - minimumRun)).map { Array(keys[$0..<($0 + minimumRun)]) })
    }

    private static let wordCharacters = CharacterSet.alphanumerics.union(.nonBaseCharacters)

    /// Case and punctuation differ between two recognitions of the same words. Combining marks stay:
    /// in Hindi, Kannada and other Indic scripts the vowel signs are what tell words apart.
    static func normalize(_ word: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in word.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil).unicodeScalars
        where wordCharacters.contains(scalar) { scalars.append(scalar) }
        return String(scalars)
    }
}
