import Foundation

/// Cleans the short meeting title an agent suggests with its summary. A suggestion that is generic,
/// too long to be a title, or still carries a redaction placeholder is dropped rather than shown.
public enum MeetingTitleSuggestion {
    /// Titles longer than this are cut at a word boundary.
    public static let maxLength = 60
    public static let maxWords = 8

    /// Words that say nothing about the meeting on their own.
    static let generic: Set<String> = [
        "meeting", "untitled", "untitled meeting", "call", "sync", "discussion", "chat", "conversation", "catch up", "catch-up",
        "check in", "check-in", "notes", "meeting notes", "recording", "transcript", "summary", "general discussion", "team meeting",
        "weekly meeting", "quick call", "quick sync", "n/a", "none", "null", "unknown", "title",
    ]

    /// The cleaned title, or nil when nothing usable is left.
    public static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        // First non-empty line only; models sometimes add an explanation underneath.
        guard var text = raw.split(whereSeparator: \.isNewline).lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        // A redacted value must not become a title: the placeholder would be restored to the real value on this Mac
        // and show up in lists, exports and synced documents.
        if containsRedactionPlaceholder(text) { return nil }
        // Markdown and label noise: "# Title", "**Title**", "Title: …".
        text = text.replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        text = text.replacingOccurrences(of: #"^(?i:(?:suggested\s+)?(?:meeting\s+)?title)\s*[:\-–—]\s*"#, with: "", options: .regularExpression)
        let wrappers = CharacterSet(charactersIn: "\"'“”‘’`*_ ")
        text = text.trimmingCharacters(in: wrappers)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        while let last = text.last, ".,;:!-–—".contains(last) { text.removeLast() }
        text = text.trimmingCharacters(in: wrappers)
        guard !text.isEmpty, text.contains(where: \.isLetter) else { return nil }
        if generic.contains(text.lowercased()) { return nil }
        // Keep it short: at most `maxWords` words and `maxLength` characters, cut between words.
        var words = text.split(separator: " ").map(String.init)
        if words.count > maxWords { words = Array(words.prefix(maxWords)) }
        while words.count > 1, words.joined(separator: " ").count > maxLength { words.removeLast() }
        text = words.joined(separator: " ")
        if text.count > maxLength { text = String(text.prefix(maxLength)).trimmingCharacters(in: .whitespaces) }
        // A dangling connector reads as a cut-off title.
        while let last = words.last, words.count > 1, ["and", "or", "of", "for", "the", "a", "an", "with", "to", "&", "-", "–", "—", "/"].contains(last.lowercased()) {
            words.removeLast()
            text = words.joined(separator: " ")
        }
        while let last = text.last, ".,;:!-–—&/".contains(last) { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !generic.contains(text.lowercased()) else { return nil }
        return text
    }

    /// True when the text holds one of `Redactor`'s placeholders, such as "[phone 1]".
    public static func containsRedactionPlaceholder(_ text: String) -> Bool {
        let kinds = Redactor.Kind.allCases.map(\.rawValue).joined(separator: "|")
        return text.range(of: #"\[(?:\#(kinds)) \d+\]"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
