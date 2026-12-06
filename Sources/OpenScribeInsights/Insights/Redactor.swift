import Foundation

/// Replaces sensitive values with numbered placeholders before any text leaves OpenScribe for an agent.
/// The mapping stays local so the summary can be shown with the real values restored.
public struct Redactor: Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case email, phone, card, aadhaar, pan, iban, secret, custom
        var label: String { rawValue }
    }

    public struct Result: Equatable, Sendable {
        public var text: String
        /// Placeholder → original, e.g. "[phone 1]" → "+91 98450 12345".
        public var replacements: [String: String]
    }

    public var enabledKinds: Set<Kind>
    public var customTerms: [String]

    /// Emails are left alone by default: attendee matching and follow-up drafts need them.
    public init(enabledKinds: Set<Kind> = Set(Kind.allCases).subtracting([.email]), customTerms: [String] = []) {
        self.enabledKinds = enabledKinds
        self.customTerms = customTerms.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 2 }
    }

    private static let patterns: [(Kind, String)] = [
        // Secrets first so a key containing digits isn't half-matched as a phone number.
        (.secret, #"(?i)\b(?:password|passcode|pwd|pin|otp|secret|api[ _-]?key|token)\b\s*(?:is|=|:)?\s*["']?([^\s"',.;]{4,})"#),
        (.secret, #"\b(?:sk|pk|rk|ghp|gho|xox[abpr]|AKIA)[-_A-Za-z0-9]{12,}\b"#),
        (.email, #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#),
        (.iban, #"\b[A-Z]{2}\d{2}(?:\s?[A-Z0-9]{4}){3,7}(?:\s?[A-Z0-9]{1,3})?\b"#),
        (.pan, #"\b[A-Z]{5}\d{4}[A-Z]\b"#),
        (.card, #"\b(?:\d[ -]?){13,19}\b"#),
        (.aadhaar, #"\b\d{4}\s?\d{4}\s?\d{4}\b"#),
        // Phones: international with "+", Indian mobiles (10 digits from 6–9), or (555) 123-4567. Plain digit
        // groups such as order numbers are left alone.
        (.phone, #"\+\d{1,3}[\s-]?\d[\d\s-]{6,14}\d\b"#),
        (.phone, #"\b[6-9]\d{4}[\s-]?\d{5}\b"#),
        (.phone, #"\(\d{3}\)\s?\d{3}-\d{4}\b"#),
    ]

    public func redact(_ text: String) -> Result {
        var state = State()
        return Result(text: redact(text, state: &state), replacements: state.replacements)
    }

    /// Redacts many strings with one shared numbering, so "[phone 1]" means the same number everywhere.
    public func redact(_ texts: [String]) -> (texts: [String], replacements: [String: String]) {
        var state = State()
        let output = texts.map { redact($0, state: &state) }
        return (output, state.replacements)
    }

    public static func restore(_ text: String, replacements: [String: String]) -> String {
        replacements.keys.sorted { $0.count > $1.count }.reduce(text) { $0.replacingOccurrences(of: $1, with: replacements[$1]!) }
    }

    struct State {
        var replacements: [String: String] = [:]
        var byValue: [String: String] = [:]
        var counts: [Kind: Int] = [:]
        mutating func placeholder(_ kind: Kind, for value: String) -> String {
            let key = kind.rawValue + "|" + value.filter { !$0.isWhitespace && $0 != "-" }
            if let existing = byValue[key] { return existing }
            counts[kind, default: 0] += 1
            let placeholder = "[\(kind.label) \(counts[kind]!)]"
            byValue[key] = placeholder
            replacements[placeholder] = value
            return placeholder
        }
    }

    private func redact(_ input: String, state: inout State) -> String {
        var text = input
        if enabledKinds.contains(.custom) {
            for term in customTerms.sorted(by: { $0.count > $1.count }) {
                let pattern = "(?i)\\b" + NSRegularExpression.escapedPattern(for: term) + "\\b"
                text = replace(pattern, in: text, kind: .custom, group: 0, state: &state, validate: { _ in true })
            }
        }
        for (kind, pattern) in Self.patterns where enabledKinds.contains(kind) {
            let group = kind == .secret && pattern.hasPrefix("(?i)") ? 1 : 0
            text = replace(pattern, in: text, kind: kind, group: group, state: &state, validate: { value in
                let digits = value.filter(\.isNumber)
                switch kind {
                case .card: return (13...19).contains(digits.count) && Self.luhn(digits)
                case .aadhaar: return digits.count == 12 && digits.first.map { $0 != "0" && $0 != "1" } == true && Self.verhoeff(digits)
                case .phone: return (8...15).contains(digits.count) && !value.hasPrefix("[")
                default: return true
                }
            })
        }
        return text
    }

    private func replace(_ pattern: String, in text: String, kind: Kind, group: Int, state: inout State, validate: (String) -> Bool) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        var output = text
        // Replace from the end so earlier ranges stay valid.
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let range = match.range(at: min(group, match.numberOfRanges - 1))
            guard range.location != NSNotFound else { continue }
            let value = ns.substring(with: range)
            // Never re-redact a placeholder.
            if value.hasPrefix("[") || isInsidePlaceholder(range, in: ns) || !validate(value) { continue }
            output = (output as NSString).replacingCharacters(in: range, with: state.placeholder(kind, for: value))
        }
        return output
    }

    private func isInsidePlaceholder(_ range: NSRange, in text: NSString) -> Bool {
        let before = text.substring(to: range.location)
        guard let open = before.lastIndex(of: "[") else { return false }
        return !before[open...].contains("]")
    }

    static func luhn(_ digits: String) -> Bool {
        var sum = 0
        for (index, character) in digits.reversed().enumerated() {
            guard var value = character.wholeNumberValue else { return false }
            if index % 2 == 1 { value *= 2; if value > 9 { value -= 9 } }
            sum += value
        }
        return sum % 10 == 0
    }

    /// Aadhaar numbers carry a Verhoeff check digit, which keeps ordinary 12-digit numbers unredacted.
    static func verhoeff(_ digits: String) -> Bool {
        let d: [[Int]] = [[0,1,2,3,4,5,6,7,8,9],[1,2,3,4,0,6,7,8,9,5],[2,3,4,0,1,7,8,9,5,6],[3,4,0,1,2,8,9,5,6,7],[4,0,1,2,3,9,5,6,7,8],
                          [5,9,8,7,6,0,4,3,2,1],[6,5,9,8,7,1,0,4,3,2],[7,6,5,9,8,2,1,0,4,3],[8,7,6,5,9,3,2,1,0,4],[9,8,7,6,5,4,3,2,1,0]]
        let p: [[Int]] = [[0,1,2,3,4,5,6,7,8,9],[1,5,7,6,2,8,3,0,9,4],[5,8,0,3,7,9,6,1,4,2],[8,9,1,6,0,4,3,5,2,7],
                          [9,4,5,3,1,2,6,8,7,0],[4,2,8,6,5,7,3,9,0,1],[2,7,9,3,8,0,6,4,1,5],[7,0,4,6,9,1,3,2,5,8]]
        var c = 0
        for (index, character) in digits.reversed().enumerated() {
            guard let value = character.wholeNumberValue else { return false }
            c = d[c][p[index % 8][value]]
        }
        return c == 0
    }
}

/// Tags each transcript entry with the languages it contains, so code-switched meetings (English with
/// Hindi or Kannada) are summarized correctly. Script detection runs everywhere; romanized Hindi is
/// recognised from common function words. On macOS a NaturalLanguage-backed detector can be injected.
public struct LanguageTagger: Sendable {
    public var detector: (@Sendable (String) -> [String])?
    public init(detector: (@Sendable (String) -> [String])? = nil) { self.detector = detector }

    private static let romanizedHindi: Set<String> = ["hai", "hain", "nahi", "nahin", "kya", "kyun", "matlab", "accha", "acha", "theek", "thik",
                                                      "haan", "bhai", "yaar", "karna", "karenge", "karo", "chalo", "abhi", "kal", "aur", "lekin",
                                                      "toh", "bas", "ho", "hoga", "wala", "wali", "mein", "hum", "aap", "kuch", "bahut"]
    private static let romanizedKannada: Set<String> = ["illa", "maadi", "beku", "gothilla", "yenu", "swalpa", "aytu", "houdu", "banni", "naanu", "neevu", "guru"]

    public func languages(in text: String) -> [String] {
        if let detector { let detected = detector(text); if !detected.isEmpty { return detected } }
        var found: [String] = []
        var latin = 0, total = 0
        for scalar in text.unicodeScalars where CharacterSet.letters.contains(scalar) {
            total += 1
            switch scalar.value {
            case 0x0900...0x097F: if !found.contains("hi") { found.append("hi") }
            case 0x0C80...0x0CFF: if !found.contains("kn") { found.append("kn") }
            case 0x0B80...0x0BFF: if !found.contains("ta") { found.append("ta") }
            case 0x0C00...0x0C7F: if !found.contains("te") { found.append("te") }
            case 0x0041...0x024F: latin += 1
            default: break
            }
        }
        if latin > 0 {
            let words = text.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
            let hindiHits = words.filter(Self.romanizedHindi.contains).count
            let kannadaHits = words.filter(Self.romanizedKannada.contains).count
            let english = words.count - hindiHits - kannadaHits
            if english > 0 || (hindiHits == 0 && kannadaHits == 0) { found.insert("en", at: 0) }
            if hindiHits >= 2 || (hindiHits >= 1 && words.count <= 6), !found.contains("hi") { found.append("hi") }
            if kannadaHits >= 1, !found.contains("kn") { found.append("kn") }
        }
        return total == 0 ? [] : found
    }

    public func tag(_ transcript: InsightsTranscript) -> InsightsTranscript {
        var tagged = transcript
        for index in tagged.entries.indices where tagged.entries[index].languages.isEmpty {
            tagged.entries[index].languages = languages(in: tagged.entries[index].text)
        }
        return tagged
    }

    /// The main language and any others that make up at least 10% of entries.
    public static func summary(_ transcript: InsightsTranscript) -> MeetingInsights.Language {
        var counts: [String: Int] = [:]
        for entry in transcript.entries { for language in entry.languages { counts[language, default: 0] += 1 } }
        let sorted = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        guard let primary = sorted.first?.key else { return .init() }
        let threshold = max(1, transcript.entries.count / 10)
        return .init(primary: primary, others: sorted.dropFirst().filter { $0.value >= threshold }.map(\.key))
    }
}
