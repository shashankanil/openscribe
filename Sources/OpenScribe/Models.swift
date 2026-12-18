import AppKit
import Foundation

enum CapturePhase: String, Codable, CaseIterable {
    case idle
    case recording
    case transcribing
    case cleaning
    case ready
    case failed

    var label: String {
        switch self {
        case .idle: return "Ready"
        case .recording: return "Listening"
        case .transcribing: return "Transcribing"
        case .cleaning: return "Polishing"
        case .ready: return "Ready"
        case .failed: return "Needs attention"
        }
    }
}

enum SpeechProvider: String, Codable, CaseIterable, Identifiable {
    case openRouter
    case openAI
    case groq
    case deepgram
    case assemblyAI
    case mistral
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .openAI: return "OpenAI"
        case .groq: return "Groq"
        case .deepgram: return "Deepgram"
        case .mistral: return "Mistral"
        case .assemblyAI: return "AssemblyAI"
        case .custom: return "Custom OpenAI-compatible"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .openAI: return "https://api.openai.com/v1"
        case .groq: return "https://api.groq.com/openai/v1"
        case .deepgram: return "https://api.deepgram.com/v1"
        case .mistral: return "https://api.mistral.ai/v1"
        case .assemblyAI: return "https://api.assemblyai.com/v2"
        case .custom: return "https://example.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .openRouter: return "mistralai/voxtral-mini-transcribe"
        case .openAI: return "gpt-4o-mini-transcribe"
        case .groq: return "whisper-large-v3-turbo"
        case .deepgram: return "nova-3"
        case .mistral: return "voxtral-mini-transcribe-realtime-2602"
        case .assemblyAI: return "best"
        case .custom: return "whisper-1"
        }
    }
}

enum LanguageModelProvider: String, Codable, CaseIterable, Identifiable {
    case openRouter
    case openAI
    case anthropic
    case google
    case groq
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .google: return "Google Gemini"
        case .groq: return "Groq"
        case .custom: return "Custom"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .openAI: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com"
        case .google: return "https://generativelanguage.googleapis.com"
        case .groq: return "https://api.groq.com/openai/v1"
        case .custom: return "https://example.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        // Fast models suit editing. Replacements follow each provider's deprecation notes (see LanguageModelRules).
        case .openRouter: return "openai/gpt-5.6-luna"
        case .openAI: return "gpt-6-luna"
        case .anthropic: return "claude-haiku-5-5"
        case .google: return "gemini-3.8-flash"
        case .groq: return "openai/gpt-oss-120b"
        case .custom: return "gpt-4o-mini"
        }
    }
}

enum WritingTone: String, Codable, CaseIterable, Identifiable {
    case natural
    case casual
    case formal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .natural: return "Natural"
        case .casual: return "Casual"
        case .formal: return "Formal"
        }
    }

    var instruction: String {
        switch self {
        case .natural: return "Keep the speaker's natural voice and directness."
        case .casual: return "Use a relaxed, conversational tone with contractions where they fit."
        case .formal: return "Use a polished, professional tone without sounding stiff."
        }
    }
}

enum DictationMode: String, Codable, CaseIterable, Identifiable {
    case toggle
    case holdToTalk
    var id: String { rawValue }
    var title: String {
        switch self {
        case .toggle: return "Toggle"
        case .holdToTalk: return "Hold to talk"
        }
    }
    var detail: String {
        switch self {
        case .toggle: return "Press once to start, press again to stop."
        case .holdToTalk: return "Hold to record, release to transcribe."
        }
    }
}
enum ShortcutFormatter {
    static let supportedModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command, .function]

    static func display(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String? = nil) -> String {
        if let lone = KeyShortcut.modifierKeys[keyCode] {
            return lone.name
        }
        let mouse = keyCode >= KeyShortcut.mouseBase ? KeyShortcut.mouseButtonName(Int(keyCode - KeyShortcut.mouseBase)) : nil
        var symbols = ""
        if modifiers.contains(.control) { symbols += "⌃" }
        if modifiers.contains(.option) { symbols += "⌥" }
        if modifiers.contains(.shift) { symbols += "⇧" }
        if modifiers.contains(.command) { symbols += "⌘" }
        if let mouse { return symbols.isEmpty ? mouse : "\(symbols) \(mouse)" }
        let named = keyName(for: keyCode)
        let printable = characters.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            return trimmed.isEmpty || trimmed.unicodeScalars.contains { $0.properties.generalCategory == .privateUse } ? nil : trimmed.uppercased()
        }
        let key = named.hasPrefix("Key ") ? (printable ?? named) : (Self.namedKeys.contains(keyCode) ? named : (printable ?? named))
        return symbols.isEmpty ? key : "\(symbols) \(key)"
    }

    /// Keys whose name reads better than the character they type (Space, arrows, F-keys…).
    private static let namedKeys: Set<UInt16> = Set<UInt16>([49, 36, 48, 53, 51, 123, 124, 125, 126, 117, 115, 119, 116, 121, 76])
        .union(KeyShortcut.functionKeys)

    private static func keyName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 49: return "Space"
        case 36: return "Return"
        case 48: return "Tab"
        case 53: return "Escape"
        case 51: return "Delete"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 23: return "5"
        case 22: return "6"
        case 26: return "7"
        case 28: return "8"
        case 25: return "9"
        case 29: return "0"
        case 27: return "-"
        case 24: return "="
        case 33: return "["
        case 30: return "]"
        case 41: return ";"
        case 39: return "'"
        case 43: return ","
        case 47: return "."
        case 44: return "/"
        case 42: return "\\"
        case 50: return "`"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 17: return "T"
        case 16: return "Y"
        case 32: return "U"
        case 34: return "I"
        case 31: return "O"
        case 35: return "P"
        case 37: return "L"
        case 38: return "J"
        case 40: return "K"
        case 45: return "N"
        case 46: return "M"
        case 63: return "Globe"
        case 105: return "F13"
        case 107: return "F14"
        case 113: return "F15"
        case 106: return "F16"
        case 64: return "F17"
        case 79: return "F18"
        case 80: return "F19"
        case 90: return "F20"
        case 117: return "⌦"
        case 115: return "Home"
        case 119: return "End"
        case 116: return "Page Up"
        case 121: return "Page Down"
        case 76: return "Enter"
        case 10: return "§"
        default: return "Key \(keyCode)"
        }
    }
}


enum FlowThemeVariant: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    /// `nil` follows the macOS appearance.
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    // Retired themes (such as the original paper look) follow the system appearance.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = FlowThemeVariant(rawValue: raw) ?? .system
    }
}

struct AppSettings: Codable, Equatable {
    var speechProvider: SpeechProvider = .openRouter
    var speechBaseURL: String = SpeechProvider.openRouter.defaultBaseURL
    var speechModel: String = SpeechProvider.openRouter.defaultModel

    var languageModelProvider: LanguageModelProvider = .openRouter
    var languageModelBaseURL: String = LanguageModelProvider.openRouter.defaultBaseURL
    var languageModel: String = LanguageModelProvider.openRouter.defaultModel

    var writingTone: WritingTone = .natural
    var customVocabulary: [String] = []
    var correctionRules: [CorrectionRule] = []
    var cleanupStrength: CleanupStrength = .clear
    /// Send the dictionary to the speech model as spelling hints.
    var speechHints = true
    /// Understand spoken corrections such as spelling a word out.
    var spokenCorrections = true
    /// Add words the speaker spells out to the vocabulary.
    var learnSpelledWords = true
    /// Model that classifies spoken corrections. Empty uses the writing model.
    var correctionModel = ""

    var automaticStreaming = true
    var dictationLiveTranscription = true
    var meetingLiveTranscription = true
    /// Deepgram English variant (`EnglishVariant` raw value). Empty follows the Mac's time zone.
    var speechEnglishVariant = ""
    /// Correct each meeting transcript section with the writing model after transcription.
    var meetingTranscriptCleanup = false
    var calendarEnabled = false
    var calendarIDs: [String] = []
    var calendarExcludedTitles: [String] = []
    var calendarAutoStart = true
    var calendarMeetingsOnly = true
    var calendarSummarize = true
    var microphoneDeviceUID = ""
    var interactionSounds = true
    var snippets: [VoiceSnippet] = []
    var appWritingTones: [String: WritingTone] = [:]

    var cleanupEnabled = true
    var pasteIntoFocusedApp = true
    var saveRawAudio = false
    /// New profiles keep the Flowbar on screen so it's discoverable; a saved choice (on or off) is kept.
    var showOverlayWhenIdle = true
    var shortcutDisplay = "⌥ Space"
    var shortcutKeyCode: UInt16 = 49
    var shortcutModifiers: UInt = NSEvent.ModifierFlags.option.rawValue
    var overlayPosition = "right"
    var showDictationPreview = true
    /// Live words beside the Flowbar while dictating or holding push to talk; dictation only, never meetings.
    /// Stored as `showDictationPreview`, so saved choices carry over. It only changes what is shown:
    /// `dictationLiveTranscription` still decides whether audio is transcribed during the recording.
    var showLiveDictationText: Bool {
        get { showDictationPreview }
        set { showDictationPreview = newValue }
    }
    var dictationMode: DictationMode = .toggle
    var theme: FlowThemeVariant = .system
    /// Colour of the Flowbar's line while dictating (hands-free stays green so the mode is clear).
    var dictationLine = FlowLineColor(preset: .ember)
    /// Colour of the Flowbar's line while a meeting records.
    var meetingLine = FlowLineColor(preset: .coral)
    /// First shortcut of each action, kept for older builds. `shortcutBindings` is the source of truth.
    var shortcuts: [String: KeyShortcut] = Dictionary(uniqueKeysWithValues: ShortcutDefaults.bindings.map { ($0.key.rawValue, $0.value) })
    /// Every shortcut for each action. An action can have several.
    var shortcutBindings: [String: [KeyShortcut]] = ShortcutDefaults.lists
    /// Where the Flowbar was dragged to. `nil` uses the preset in `overlayPosition`.
    var flowbarPlacement: FlowbarPlacement?
    var meetingMicrophone = true
    var meetingSystemAudio = true
    var meetingSummarize = true
    /// Upload notes and meetings to OpenScribe Cloud so LLM clients can reach them over remote MCP.
    var cloudSyncEnabled = false
    /// A self-hosted OpenScribe Cloud. Empty uses the hosted service.
    var cloudServerURL = ""
    /// Also upload screenshots and meeting recordings (stored in Cloudflare R2) when syncing.
    var cloudSyncScreenshots = false
    var cloudSyncRecordings = false
    /// Legacy builds enabled media by default. Pause uploads and removal until the user reviews it.
    var cloudMediaReviewPending = false
    /// Accept paired Android phones on the local network (docs/PHONE-LINK.md).
    var phoneLinkEnabled = false
    /// Send text copied on the Mac to connected phones.
    var phoneClipboardToPhone = true
    /// Let phones put text on the Mac clipboard.
    var phoneClipboardFromPhone = true
    /// Paired phones transcribe press-to-talk themselves with this Mac's transcription connection, sending only text.
    var phoneTranscribesLocally = true
    /// Claude Code summaries, privacy, ticket and decision-log settings (docs/MEETING-INTELLIGENCE.md).
    var intelligence = MeetingIntelligenceSettings()

    private enum CodingKeys: String, CodingKey {
        case speechProvider, speechBaseURL, speechModel
        case languageModelProvider, languageModelBaseURL, languageModel
        case dictationLiveTranscription, meetingLiveTranscription, automaticStreaming, speechEnglishVariant, meetingTranscriptCleanup
        case calendarEnabled, calendarIDs, calendarExcludedTitles, calendarAutoStart, calendarMeetingsOnly, calendarSummarize
        case writingTone, customVocabulary, correctionRules, cleanupStrength
        case speechHints, spokenCorrections, learnSpelledWords, correctionModel
        case cleanupEnabled, pasteIntoFocusedApp, saveRawAudio
        case showOverlayWhenIdle, showDictationPreview, shortcutDisplay, shortcutKeyCode, shortcutModifiers, overlayPosition
        case dictationMode, theme, dictationLine, meetingLine, interactionSounds, snippets, appWritingTones, microphoneDeviceUID
        case shortcuts, shortcutBindings, flowbarPlacement, meetingMicrophone, meetingSystemAudio, meetingSummarize
        case cloudSyncEnabled, cloudServerURL, cloudSyncScreenshots, cloudSyncRecordings, cloudMediaReviewPending
        case phoneLinkEnabled, phoneClipboardToPhone, phoneClipboardFromPhone, phoneTranscribesLocally
        case intelligence
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSpeechProvider = try container.decodeIfPresent(SpeechProvider.self, forKey: .speechProvider) ?? .openRouter
        let decodedSpeechBaseURL = try container.decodeIfPresent(String.self, forKey: .speechBaseURL) ?? decodedSpeechProvider.defaultBaseURL
        let decodedSpeechModel = try container.decodeIfPresent(String.self, forKey: .speechModel) ?? decodedSpeechProvider.defaultModel
        if decodedSpeechProvider == .custom,
           decodedSpeechBaseURL == SpeechProvider.custom.defaultBaseURL,
           decodedSpeechModel == SpeechProvider.custom.defaultModel {
            speechProvider = .openRouter
            speechBaseURL = SpeechProvider.openRouter.defaultBaseURL
            speechModel = SpeechProvider.openRouter.defaultModel
        } else {
            speechProvider = decodedSpeechProvider
            speechBaseURL = decodedSpeechBaseURL
            speechModel = decodedSpeechModel
        }
        languageModelProvider = try container.decodeIfPresent(LanguageModelProvider.self, forKey: .languageModelProvider) ?? .openRouter
        languageModelBaseURL = try container.decodeIfPresent(String.self, forKey: .languageModelBaseURL) ?? languageModelProvider.defaultBaseURL
        writingTone = try container.decodeIfPresent(WritingTone.self, forKey: .writingTone) ?? .natural
        customVocabulary = try container.decodeIfPresent([String].self, forKey: .customVocabulary) ?? []
        correctionRules = try container.decodeIfPresent([CorrectionRule].self, forKey: .correctionRules) ?? []
        cleanupStrength = try container.decodeIfPresent(CleanupStrength.self, forKey: .cleanupStrength) ?? .clear
        speechHints = try container.decodeIfPresent(Bool.self, forKey: .speechHints) ?? true
        spokenCorrections = try container.decodeIfPresent(Bool.self, forKey: .spokenCorrections) ?? true
        learnSpelledWords = try container.decodeIfPresent(Bool.self, forKey: .learnSpelledWords) ?? true
        correctionModel = try container.decodeIfPresent(String.self, forKey: .correctionModel) ?? ""
        languageModel = try container.decodeIfPresent(String.self, forKey: .languageModel) ?? languageModelProvider.defaultModel
        // A saved model the provider has shut down would fail every polish; move it to the current equivalent.
        if let current = LanguageModelRules.replacement(forRetired: languageModel, provider: languageModelProvider) { languageModel = current }
        if let current = LanguageModelRules.replacement(forRetired: correctionModel, provider: languageModelProvider) { correctionModel = current }
        cleanupEnabled = try container.decodeIfPresent(Bool.self, forKey: .cleanupEnabled) ?? true
        pasteIntoFocusedApp = try container.decodeIfPresent(Bool.self, forKey: .pasteIntoFocusedApp) ?? true
        saveRawAudio = try container.decodeIfPresent(Bool.self, forKey: .saveRawAudio) ?? false
        showOverlayWhenIdle = try container.decodeIfPresent(Bool.self, forKey: .showOverlayWhenIdle) ?? true
        shortcutDisplay = try container.decodeIfPresent(String.self, forKey: .shortcutDisplay) ?? "⌥ Space"
        shortcutKeyCode = try container.decodeIfPresent(UInt16.self, forKey: .shortcutKeyCode) ?? 49
        shortcutModifiers = try container.decodeIfPresent(UInt.self, forKey: .shortcutModifiers) ?? NSEvent.ModifierFlags.option.rawValue
        overlayPosition = try container.decodeIfPresent(String.self, forKey: .overlayPosition) ?? "right"
        showDictationPreview = try container.decodeIfPresent(Bool.self, forKey: .showDictationPreview) ?? true
        dictationMode = try container.decodeIfPresent(DictationMode.self, forKey: .dictationMode) ?? .toggle
        dictationLine = (try? container.decodeIfPresent(FlowLineColor.self, forKey: .dictationLine)) ?? FlowLineColor(preset: .ember)
        meetingLine = (try? container.decodeIfPresent(FlowLineColor.self, forKey: .meetingLine)) ?? FlowLineColor(preset: .coral)
        automaticStreaming = try container.decodeIfPresent(Bool.self, forKey: .automaticStreaming) ?? true
        dictationLiveTranscription = try container.decodeIfPresent(Bool.self, forKey: .dictationLiveTranscription) ?? true
        meetingLiveTranscription = try container.decodeIfPresent(Bool.self, forKey: .meetingLiveTranscription) ?? true
        speechEnglishVariant = try container.decodeIfPresent(String.self, forKey: .speechEnglishVariant) ?? ""
        meetingTranscriptCleanup = try container.decodeIfPresent(Bool.self, forKey: .meetingTranscriptCleanup) ?? false
        calendarEnabled = try container.decodeIfPresent(Bool.self, forKey: .calendarEnabled) ?? false
        calendarIDs = try container.decodeIfPresent([String].self, forKey: .calendarIDs) ?? []
        calendarExcludedTitles = try container.decodeIfPresent([String].self, forKey: .calendarExcludedTitles) ?? []
        calendarAutoStart = try container.decodeIfPresent(Bool.self, forKey: .calendarAutoStart) ?? true
        calendarMeetingsOnly = try container.decodeIfPresent(Bool.self, forKey: .calendarMeetingsOnly) ?? true
        calendarSummarize = try container.decodeIfPresent(Bool.self, forKey: .calendarSummarize) ?? true
        microphoneDeviceUID = try container.decodeIfPresent(String.self, forKey: .microphoneDeviceUID) ?? ""
        interactionSounds = try container.decodeIfPresent(Bool.self, forKey: .interactionSounds) ?? true
        snippets = try container.decodeIfPresent([VoiceSnippet].self, forKey: .snippets) ?? []
        appWritingTones = try container.decodeIfPresent([String: WritingTone].self, forKey: .appWritingTones) ?? [:]
        theme = try container.decodeIfPresent(FlowThemeVariant.self, forKey: .theme) ?? .system
        shortcuts = try container.decodeIfPresent([String: KeyShortcut].self, forKey: .shortcuts)
            ?? ShortcutDefaults.migrated(keyCode: shortcutKeyCode, modifiers: shortcutModifiers, display: shortcutDisplay, mode: dictationMode)
        shortcutBindings = try container.decodeIfPresent([String: [KeyShortcut]].self, forKey: .shortcutBindings)
            ?? shortcuts.mapValues { [$0] }
        // Actions introduced in a later version get their default key once, if nothing else uses it.
        // A removed shortcut is stored as an empty list, so this never brings one back.
        for action in ShortcutDefaults.addedLater where shortcutBindings[action.rawValue] == nil {
            guard let shortcut = ShortcutDefaults.bindings[action],
                  !shortcutBindings.values.joined().contains(where: { $0.conflicts(with: shortcut) }) else { continue }
            shortcutBindings[action.rawValue] = [shortcut]
        }
        flowbarPlacement = try container.decodeIfPresent(FlowbarPlacement.self, forKey: .flowbarPlacement)
        meetingMicrophone = try container.decodeIfPresent(Bool.self, forKey: .meetingMicrophone) ?? true
        meetingSystemAudio = try container.decodeIfPresent(Bool.self, forKey: .meetingSystemAudio) ?? true
        meetingSummarize = try container.decodeIfPresent(Bool.self, forKey: .meetingSummarize) ?? true
        cloudSyncEnabled = try container.decodeIfPresent(Bool.self, forKey: .cloudSyncEnabled) ?? false
        cloudServerURL = try container.decodeIfPresent(String.self, forKey: .cloudServerURL) ?? ""
        let pending = try container.decodeIfPresent(Bool.self, forKey: .cloudMediaReviewPending)
        cloudMediaReviewPending = pending ?? cloudSyncEnabled
        if pending != nil {
            cloudSyncScreenshots = try container.decodeIfPresent(Bool.self, forKey: .cloudSyncScreenshots) ?? false
            cloudSyncRecordings = try container.decodeIfPresent(Bool.self, forKey: .cloudSyncRecordings) ?? false
        }
        phoneLinkEnabled = try container.decodeIfPresent(Bool.self, forKey: .phoneLinkEnabled) ?? false
        phoneClipboardToPhone = try container.decodeIfPresent(Bool.self, forKey: .phoneClipboardToPhone) ?? true
        phoneClipboardFromPhone = try container.decodeIfPresent(Bool.self, forKey: .phoneClipboardFromPhone) ?? true
        phoneTranscribesLocally = try container.decodeIfPresent(Bool.self, forKey: .phoneTranscribesLocally) ?? true
        intelligence = (try? container.decodeIfPresent(MeetingIntelligenceSettings.self, forKey: .intelligence)) ?? MeetingIntelligenceSettings()
    }
}

/// A Flowbar position chosen by dragging, relative to the visible area of a display.
struct FlowbarPlacement: Codable, Equatable {
    var screen: String
    /// Center of the pill, as a fraction of the screen's visible frame.
    var x: Double
    var y: Double
    /// "left" or "right" when docked vertically against a side of the screen.
    var edge: String? = nil
    var displayUUID: String? = nil
}

struct NoteCapture: Identifiable, Codable, Hashable {
    var id: UUID
    var createdAt: Date
    var title: String
    var rawText: String
    var text: String
    var duration: TimeInterval
    var sourceApplication: String?
    var sourceBundleIdentifier: String?
    // Optional so captures saved before typed entries keep decoding as dictations.
    var kind: CaptureKind?
    /// File name inside the attachments folder, for screenshots.
    var attachment: String?
    var meetingID: UUID?
    /// Text found in a screenshot. Used for search only.
    var recognizedText: String?
    /// Replaced by an edit from before day notes became timelines. Kept for its original transcript and ID.
    var superseded: Bool?

    var entryKind: CaptureKind { kind ?? .dictation }
    var isVisible: Bool { superseded != true }

    var sourceLabel: String {
        sourceApplication.flatMap { $0.isEmpty ? nil : $0 } ?? "Active app unavailable"
    }

    func matches(_ query: String) -> Bool {
        [title, text, recognizedText ?? "", sourceApplication ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

enum CaptureKind: String, Codable {
    case dictation, screenshot, meeting, text

    var symbol: String {
        switch self {
        case .dictation: return "waveform"
        case .screenshot: return "camera.viewfinder"
        case .meeting: return "person.2.wave.2"
        case .text: return "text.alignleft"
        }
    }
}

struct VoiceNote: Identifiable, Codable, Hashable {
    var id = UUID()
    var createdAt = Date()
    var title: String
    var rawText: String
    var cleanedText: String
    // An explicit edit may be empty; it must not bring back the original transcript.
    var editedText: String?
    var duration: TimeInterval
    var isPinned = false
    var tags: [String] = []
    var source = "Dictation"
    var sourceApplication: String?
    var sourceBundleIdentifier: String?
    // Optional so older notes keep decoding without a storage format reset.
    var captures: [NoteCapture]?

    var isDailyNote: Bool { captures != nil }
    var lastCapturedAt: Date { captures?.last?.createdAt ?? createdAt }
    var latestText: String { captures?.last(where: { $0.isVisible && !$0.text.isEmpty })?.text ?? displayText }
    var visibleCaptures: [NoteCapture] { captures?.filter(\.isVisible) ?? [] }
    var captureCountLabel: String {
        let count = captures.map { $0.filter(\.isVisible).count } ?? 1
        return "\(count) \(count == 1 ? "entry" : "entries")"
    }
    var captureSources: [String] {
        guard let captures else { return [sourceLabel] }
        return Array(Set(captures.compactMap { $0.sourceApplication.flatMap { $0.isEmpty ? nil : $0 } })).sorted()
    }

    var asCapture: NoteCapture {
        NoteCapture(id: id, createdAt: createdAt, title: title, rawText: rawText, text: displayText,
                    duration: duration, sourceApplication: sourceApplication, sourceBundleIdentifier: sourceBundleIdentifier)
    }

    mutating func appendCaptures(_ incoming: [NoteCapture]) {
        let known = Set(captures?.map(\.id) ?? [])
        let added = incoming.filter { !known.contains($0.id) }
        guard !added.isEmpty else { return }
        if let editedText { self.editedText = Self.join([editedText] + added.map(\.text)) }
        captures = ((captures ?? []) + added).sorted { $0.createdAt < $1.createdAt }
        recomputeFromCaptures()
    }

    /// Replace one entry of a day note, keeping the combined text in step.
    mutating func updateCapture(_ capture: NoteCapture) {
        guard let index = captures?.firstIndex(where: { $0.id == capture.id }) else { return }
        captures?[index] = capture
        recomputeFromCaptures()
    }

    mutating func removeCapture(_ id: UUID) {
        captures?.removeAll { $0.id == id }
        recomputeFromCaptures()
    }

    private mutating func recomputeFromCaptures() {
        let entries = captures ?? []
        // Written entries have no transcript of their own; their rawText only points back to replaced dictations.
        rawText = Self.join(entries.filter { $0.entryKind != .text }.map(\.rawText))
        cleanedText = Self.join(entries.filter(\.isVisible).map(\.text))
        duration = entries.reduce(0) { $0 + $1.duration }
        createdAt = entries.first?.createdAt ?? createdAt
        let apps = Set(entries.compactMap(\.sourceApplication))
        sourceApplication = apps.count == 1 ? apps.first : nil
        let bundles = Set(entries.compactMap(\.sourceBundleIdentifier))
        sourceBundleIdentifier = bundles.count == 1 ? bundles.first : nil
    }

    /// Day notes used to be edited as one body. Keep such an edit as a written entry so the
    /// timeline can show it, while the original dictations stay available as its source.
    func migratedToTimeline() -> VoiceNote {
        guard isDailyNote, let edited = editedText, let entries = captures else { return self }
        var note = self
        note.editedText = nil
        let visible = entries.filter(\.isVisible)
        if edited != Self.join(visible.map(\.text)) {
            let start = visible.first?.createdAt ?? createdAt
            var replaced = entries.map { entry -> NoteCapture in
                var entry = entry
                if entry.isVisible && (entry.entryKind == .dictation || entry.entryKind == .text) { entry.superseded = true }
                return entry
            }
            let originals = Self.join(replaced.filter { $0.superseded == true }.map { $0.rawText.isEmpty ? $0.text : $0.rawText })
            replaced.append(NoteCapture(id: UUID(), createdAt: start, title: "", rawText: originals, text: edited, duration: 0,
                                        sourceApplication: nil, sourceBundleIdentifier: nil, kind: .text))
            note.captures = replaced.sorted { $0.createdAt < $1.createdAt }
        }
        note.recomputeFromCaptures()
        return note
    }

    /// A pending editor save must retain dictations that arrived after editing began.
    func mergingNewCaptures(from stored: VoiceNote) -> VoiceNote {
        let known = Set(captures?.map(\.id) ?? [])
        let added = (stored.captures ?? []).filter { !known.contains($0.id) }
        guard !added.isEmpty else { return self }
        var merged = self
        merged.appendCaptures(added)
        // Keep the user's in-progress body, including an intentionally empty edit.
        if editedText != nil { merged.editedText = Self.join([displayText] + added.map(\.text)) }
        return merged
    }

    private static func join(_ texts: [String]) -> String {
        texts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var displayText: String {
        // A day note shows exactly its visible entries, even when they were cleared.
        if isDailyNote && editedText == nil { return cleanedText }
        return editedText ?? (cleanedText.isEmpty ? rawText : cleanedText)
    }

    var displayTitle: String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty && name != "Untitled note" { return name }
        let firstLine = displayText.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let words = firstLine.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.isEmpty ? "Untitled note" : String(words.prefix(64))
    }

    var hasContent: Bool {
        !displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (!title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title != "Untitled note")
    }

    var relativeDate: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: createdAt, relativeTo: Date())
    }

    var timestampLabel: String {
        createdAt.formatted(date: .abbreviated, time: .shortened)
    }

    var sourceLabel: String {
        if isDailyNote {
            let sources = captureSources
            if sources.isEmpty { return "Day note" }
            return sources.count <= 2 ? sources.joined(separator: ", ") : "\(sources.count) apps"
        }
        if let sourceApplication, !sourceApplication.isEmpty {
            return sourceApplication
        }
        return source == "Dictation" ? "Active app unavailable" : source
    }
}

struct VoiceSnippet: Identifiable, Codable, Equatable {
    var id = UUID()
    var trigger: String
    var replacement: String

    // Match a complete utterance so ordinary sentences never expand unexpectedly.
    static func expansion(for text: String, snippets: [VoiceSnippet]) -> String? {
        let key = normalized(text)
        guard !key.isEmpty else { return nil }
        return snippets.first {
            normalized($0.trigger) == key && !$0.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }?.replacement
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}


/// A colour for the Flowbar's live line: a preset, or any colour as `#RRGGBB`.
struct FlowLineColor: Codable, Equatable {
    enum Preset: String, Codable, CaseIterable, Identifiable {
        case ember, coral, ocean, mint, violet, mono, custom
        var id: String { rawValue }
        var title: String { self == .custom ? "Custom" : rawValue.capitalized }
    }

    var preset: Preset
    /// Used when `preset` is `.custom`.
    var custom: String = "#F0B863"

    init(preset: Preset, custom: String = "#F0B863") {
        self.preset = preset
        self.custom = custom
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // An unknown preset from a newer build falls back to the default instead of resetting every setting.
        preset = (try? container.decode(Preset.self, forKey: .preset)) ?? .ember
        let hex = (try? container.decodeIfPresent(String.self, forKey: .custom)) ?? nil
        custom = hex.flatMap(Self.normalizedHex) ?? "#F0B863"
    }

    /// `#RRGGBB` in upper case, or nil when the text isn't a six-digit hex colour.
    static func normalizedHex(_ text: String) -> String? {
        var hex = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, hex.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + hex
    }

    /// Red, green and blue, 0…1, of the edge (glow) colour.
    var edgeRGB: (Double, Double, Double) {
        switch preset {
        case .ember: return (0.94, 0.72, 0.39)
        case .coral: return (1.0, 0.50, 0.44)
        case .ocean: return (0.38, 0.66, 1.0)
        case .mint: return (0.36, 0.86, 0.70)
        case .violet: return (0.68, 0.52, 1.0)
        case .mono: return (0.78, 0.80, 0.84)
        case .custom:
            let value = Int(Self.normalizedHex(custom)?.dropFirst() ?? "F0B863", radix: 16) ?? 0xF0B863
            return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
        }
    }

    /// The bright middle of the line: the edge colour washed toward white.
    var coreRGB: (Double, Double, Double) {
        let (r, g, b) = edgeRGB
        return (r + (1 - r) * 0.8, g + (1 - g) * 0.8, b + (1 - b) * 0.8)
    }
}
