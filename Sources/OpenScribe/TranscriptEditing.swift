import Foundation

enum CleanupStrength: String, Codable, CaseIterable, Identifiable {
    case light, clear, concise
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var instruction: String {
        switch self {
        case .light: return "Fix punctuation and capitalization only. Keep the speaker's wording, repetitions and fillers. Do not apply a different tone."
        case .clear: return "Remove filler words, false starts and accidental repetition. Resolve explicit spoken corrections. Preserve all substantive details."
        case .concise: return "Remove fillers and tighten redundant phrasing. Preserve every fact, qualification, uncertainty, number and negation. Never summarize away details."
        }
    }
}

struct CorrectionRule: Codable, Equatable, Identifiable {
    var id = UUID()
    var heard: String
    var replacement: String

    private static func normalize(_ phrase: String) -> String {
        phrase.split(whereSeparator: \.isWhitespace).joined(separator: " ").folding(options: .caseInsensitive, locale: nil)
    }

    func save(in rules: inout [CorrectionRule]) {
        let key = Self.normalize(heard)
        rules.removeAll { $0.id == id || Self.normalize($0.heard) == key }
        rules.append(self)
    }

    /// One pass over the original text: longest matches win and replacements never cascade.
    static func apply(to text: String, rules: [CorrectionRule]) -> String {
        var replacements = [String: String]()
        for rule in rules {
            let key = normalize(rule.heard)
            guard !key.isEmpty, !rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  replacements[key] == nil else { continue }
            replacements[key] = rule.replacement
        }
        guard !replacements.isEmpty else { return text }
        let patterns = replacements.keys.sorted { $0.count > $1.count }.map { key in
            key.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\h+"#)
        }
        // Unicode boundaries avoid replacing parts of names, words, or identifiers.
        let pattern = "(?<![\\p{L}\\p{M}\\p{N}_])(?:" + patterns.joined(separator: "|") + ")(?![\\p{L}\\p{M}\\p{N}_])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let original = text as NSString
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(location: 0, length: original.length)).reversed() {
            let phrase = original.substring(with: match.range)
            if let replacement = replacements[normalize(phrase)] {
                result.replaceCharacters(in: match.range, with: replacement)
            }
        }
        return result as String
    }
}

enum TranscriptEditing {
    /// Short dictations retain all context. Long ones split near sentence/word boundaries.
    static func batches(_ text: String, limit: Int = 12_000) -> [String] {
        guard limit > 0 else { return [text] }
        var remaining = text[...]
        var result: [String] = []
        while remaining.count > limit {
            let end = remaining.index(remaining.startIndex, offsetBy: limit)
            let tailStart = remaining.index(remaining.startIndex, offsetBy: limit / 2)
            let tail = remaining[tailStart..<end]
            let sentence = tail.lastIndex(where: { ".!?\n".contains($0) })
            let boundary = sentence ?? tail.lastIndex(where: { $0.isWhitespace })
            let split = boundary.map { remaining.index(after: $0) } ?? end
            result.append(String(remaining[..<split]))
            remaining = remaining[split...]
        }
        if !remaining.isEmpty { result.append(String(remaining)) }
        return result
    }
}
