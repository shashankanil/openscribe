import Foundation

/// English variants Deepgram accepts for Nova models. Deepgram returns American spelling for all of
/// them; the variant tunes recognition to the accent.
enum EnglishVariant: String, CaseIterable, Identifiable {
    case american = "en-US", british = "en-GB", australian = "en-AU", indian = "en-IN", newZealand = "en-NZ"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .american: "American"
        case .british: "British"
        case .australian: "Australian"
        case .indian: "Indian"
        case .newZealand: "New Zealand"
        }
    }

    /// Nil for time zones without a clear English variant; Deepgram then uses its general English.
    static func forTimeZone(_ identifier: String) -> EnglishVariant? {
        switch identifier {
        case "Asia/Kolkata", "Asia/Calcutta": return .indian
        case "Europe/London", "Europe/Belfast", "Europe/Guernsey", "Europe/Isle_of_Man", "Europe/Jersey", "GB", "GB-Eire": return .british
        case "Pacific/Auckland", "Pacific/Chatham", "NZ", "NZ-CHAT": return .newZealand
        case "Pacific/Honolulu": return .american
        default:
            if identifier.hasPrefix("Australia/") { return .australian }
            if identifier.hasPrefix("America/") || identifier.hasPrefix("US/") { return .american }
            return nil
        }
    }
}

/// The `language` sent to Deepgram, limited to codes each model accepts (an unsupported pair is an HTTP 400).
/// Source: developers.deepgram.com/docs/models-languages-overview, reviewed 2026-12-16.
enum DeepgramLanguage {
    private static let regionalModels: Set<String> = ["nova-3", "nova-3-general", "nova-2", "nova-2-general"]
    private static let americanOnlyModels: Set<String> = ["nova-2-meeting", "nova-2-phonecall", "nova-2-medical", "nova-2-conversationalai"]

    /// The variant in effect: the saved choice, else the one matching the time zone.
    static func variant(preference: String, timeZone: TimeZone = .current) -> EnglishVariant? {
        EnglishVariant(rawValue: preference) ?? EnglishVariant.forTimeZone(timeZone.identifier)
    }

    /// Nil leaves `language` out, which is Deepgram's default general English.
    static func code(model: String, preference: String, timeZone: TimeZone = .current) -> String? {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let variant = variant(preference: preference, timeZone: timeZone) else { return nil }
        if regionalModels.contains(model) { return variant.rawValue }
        if americanOnlyModels.contains(model) { return variant == .american ? variant.rawValue : nil }
        return nil
    }

    static func automaticTitle(timeZone: TimeZone = .current) -> String {
        EnglishVariant.forTimeZone(timeZone.identifier).map { "Automatic (\($0.title))" } ?? "Automatic (general)"
    }

    static func detail(for settings: AppSettings, timeZone: TimeZone = .current) -> String {
        let model = settings.speechModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wanted = variant(preference: settings.speechEnglishVariant, timeZone: timeZone)
        if americanOnlyModels.contains(model), wanted != nil, wanted != .american {
            return "\(settings.speechModel) only supports American English, so general English is used. Choose nova-3 for other accents."
        }
        if !regionalModels.contains(model) && !americanOnlyModels.contains(model) {
            return "\(settings.speechModel) uses Deepgram's default English."
        }
        return "Tunes recognition to your accent. Automatic follows this Mac's time zone. Spelling stays American."
    }
}

/// Guards meeting transcript cleanup: a correction is about as long as its input. A much longer or empty
/// reply means the model answered or added text, so the transcribed section is kept instead.
enum MeetingCleanup {
    static func accept(_ cleaned: String, original: String) -> Bool {
        !cleaned.isEmpty && cleaned.count <= original.count * 3 / 2 + 40
    }
}
