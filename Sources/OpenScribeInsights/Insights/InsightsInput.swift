import Foundation

/// The transcript as handed to the agent: one entry per diarized turn, already redacted.
public struct InsightsTranscript: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        /// Stable id; for whole sections this is the existing MeetingSegment id (relative audio path).
        public var id: String
        public var start: Double
        public var end: Double
        /// "microphone" or "system".
        public var track: String
        /// Diarized voice, e.g. "S1". The microphone's main voice is the user.
        public var speakerId: String?
        /// Everyone the transcript names for this entry. Several when its words can't be divided between them.
        public var voices: [String]?
        /// BCP-47 code(s) detected for this entry, e.g. ["en", "hi"] for code-switched speech.
        public var languages: [String]
        public var text: String
        public init(id: String, start: Double, end: Double, track: String, speakerId: String? = nil, voices: [String]? = nil, languages: [String] = [], text: String) {
            self.id = id; self.start = start; self.end = end; self.track = track; self.speakerId = speakerId; self.voices = voices; self.languages = languages; self.text = text
        }
        var isShared: Bool { (voices?.count ?? 0) > 1 }
    }
    public var entries: [Entry]
    public var duration: Double
    /// Who spoke when, from local diarization. Transcript sections can span several turns, so talk time
    /// and overlap are measured from turns when they exist.
    public var turns: [SpeakerTurn]
    public init(entries: [Entry], duration: Double, turns: [SpeakerTurn] = []) { self.entries = entries; self.duration = duration; self.turns = turns }

    public var markdown: String {
        entries.map { entry in
            let who = entry.isShared ? entry.voices?.joined(separator: ", ") ?? "" : entry.speakerId ?? (entry.track == "microphone" ? "Microphone" : "System audio")
            let languages = entry.languages.isEmpty ? "" : " {\(entry.languages.joined(separator: "+"))}"
            var line = "[\(Self.stamp(entry.start))–\(Self.stamp(entry.end))] (\(entry.id)) \(who)\(languages): \(entry.text)"
            let voices = entry.voices?.count == 1 ? [] : turns(in: entry)
            if voices.count > 1 {
                line += "\n    voices: " + voices.map { "\($0.speakerId) \(Self.stamp($0.start))–\(Self.stamp($0.end))" }.joined(separator: ", ")
            }
            return line
        }.joined(separator: "\n")
    }

    /// Diarized turns on the entry's track that overlap it, clipped to the entry.
    public func turns(in entry: Entry) -> [SpeakerTurn] {
        turns.filter { $0.track == entry.track && $0.end > entry.start && $0.start < entry.end }
            .sorted { $0.start < $1.start }
            .map { SpeakerTurn(speakerId: $0.speakerId, track: $0.track, start: max($0.start, entry.start), end: min($0.end, entry.end)) }
    }

    /// Sets each entry's speaker to the voice that talks longest within it, unless the transcript names several.
    public func assigningSpeakers() -> InsightsTranscript {
        var copy = self
        for index in copy.entries.indices where copy.entries[index].speakerId == nil && !copy.entries[index].isShared {
            var totals: [String: Double] = [:]
            for turn in turns(in: copy.entries[index]) { totals[turn.speakerId, default: 0] += turn.end - turn.start }
            copy.entries[index].speakerId = totals.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
        }
        return copy
    }

    public static func stamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// One stretch of one voice. Speaker ids carry their track: "M1" (microphone), "S1" (system audio).
public struct SpeakerTurn: Codable, Equatable, Sendable {
    public var speakerId: String
    public var track: String
    public var start: Double
    public var end: Double
    public init(speakerId: String, track: String, start: Double, end: Double) { self.speakerId = speakerId; self.track = track; self.start = start; self.end = end }
}

/// A diarized voice and what OpenScribe already knows about it.
public struct SpeakerProfile: Codable, Equatable, Sendable {
    public var id: String
    public var track: String
    /// Set when the user named this voice or it matched a stored voiceprint.
    public var knownName: String?
    public var voiceprintMatch: Double?
    public var isUser: Bool
    public init(id: String, track: String, knownName: String? = nil, voiceprintMatch: Double? = nil, isUser: Bool = false) {
        self.id = id; self.track = track; self.knownName = knownName; self.voiceprintMatch = voiceprintMatch; self.isUser = isUser
    }
}

public struct Invitee: Codable, Equatable, Sendable {
    public var name: String
    public var email: String?
    public var isOrganizer: Bool
    public var isCurrentUser: Bool
    /// From the calendar: accepted, declined, tentative, pending, unknown.
    public var response: String
    public init(name: String, email: String? = nil, isOrganizer: Bool = false, isCurrentUser: Bool = false, response: String = "unknown") {
        self.name = name; self.email = email; self.isOrganizer = isOrganizer; self.isCurrentUser = isCurrentUser; self.response = response
    }
}

/// Everything besides the transcript that the agent receives (context.json).
public struct InsightsContext: Codable, Equatable, Sendable {
    public struct CarriedItem: Codable, Equatable, Sendable {
        public var ref: String
        public var kind: String // "action", "question" or "parked"
        public var text: String
        public var owner: String?
        public var due: String?
        public var meetingTitle: String
        public var meetingDate: Date
        public init(ref: String, kind: String, text: String, owner: String? = nil, due: String? = nil, meetingTitle: String, meetingDate: Date) {
            self.ref = ref; self.kind = kind; self.text = text; self.owner = owner; self.due = due; self.meetingTitle = meetingTitle; self.meetingDate = meetingDate
        }
    }
    public struct TopicCandidate: Codable, Equatable, Sendable {
        public var threadId: String
        public var title: String
        public var lastDiscussed: Date
        public var meetingCount: Int
        public var recentDecisions: [String]
        public init(threadId: String, title: String, lastDiscussed: Date, meetingCount: Int, recentDecisions: [String] = []) {
            self.threadId = threadId; self.title = title; self.lastDiscussed = lastDiscussed; self.meetingCount = meetingCount; self.recentDecisions = recentDecisions
        }
    }

    public var meetingTitle: String
    public var meetingDate: Date
    public var timeZone: String
    public var userName: String?
    public var speakers: [SpeakerProfile]
    public var invitees: [Invitee]
    public var carriedOver: [CarriedItem]
    public var topicCandidates: [TopicCandidate]
    public var audioCues: [AudioCue]
    public var connectedPlatforms: [MeetingInsights.TicketPlatform]
    public var summaryLanguage: String
    public var userNotes: String?
    public var redactionApplied: Bool

    /// What OpenScribe itself can call each voice, without the agent's guesses.
    public var speakerNames: [String: String] {
        var names: [String: String] = [:]
        // With one voice on the microphone it's the user's. In a room, the loudest voice may be someone else.
        let alone = speakers.filter { $0.track == "microphone" }.count == 1
        for profile in speakers {
            if let known = profile.knownName { names[profile.id] = known }
            else if profile.isUser, alone, let userName { names[profile.id] = userName }
        }
        return names
    }

    public init(meetingTitle: String, meetingDate: Date, timeZone: String = TimeZone.current.identifier, userName: String? = nil,
                speakers: [SpeakerProfile] = [], invitees: [Invitee] = [], carriedOver: [CarriedItem] = [], topicCandidates: [TopicCandidate] = [],
                audioCues: [AudioCue] = [], connectedPlatforms: [MeetingInsights.TicketPlatform] = [], summaryLanguage: String = "en",
                userNotes: String? = nil, redactionApplied: Bool = false) {
        self.meetingTitle = meetingTitle; self.meetingDate = meetingDate; self.timeZone = timeZone; self.userName = userName
        self.speakers = speakers; self.invitees = invitees; self.carriedOver = carriedOver; self.topicCandidates = topicCandidates
        self.audioCues = audioCues; self.connectedPlatforms = connectedPlatforms; self.summaryLanguage = summaryLanguage
        self.userNotes = userNotes; self.redactionApplied = redactionApplied
    }
}

/// Acoustic evidence measured locally, never inferred by the model.
public struct AudioCue: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case silence, overlap, loud, quiet, fastSpeech = "fast_speech" }
    public var kind: Kind
    public var start: Double
    public var end: Double
    /// Silence length, overlap length, loudness relative to the meeting median (dB), or words per minute.
    public var value: Double
    public init(kind: Kind, start: Double, end: Double, value: Double) { self.kind = kind; self.start = start; self.end = end; self.value = value }
}

public enum TalkTimeCalculator {
    /// Seconds spoken per voice. Overlapping speech counts for each speaker; the share is of total speech.
    public static func compute(_ transcript: InsightsTranscript, names: [String: String] = [:]) -> [MeetingInsights.TalkTime] {
        var totals: [String: Double] = [:]
        if transcript.turns.isEmpty {
            for entry in transcript.entries where entry.end > entry.start && !entry.text.trimmingCharacters(in: .whitespaces).isEmpty {
                totals[entry.speakerId ?? entry.track, default: 0] += entry.end - entry.start
            }
        } else {
            for turn in transcript.turns where turn.end > turn.start { totals[turn.speakerId, default: 0] += turn.end - turn.start }
        }
        let all = totals.values.reduce(0, +)
        guard all > 0 else { return [] }
        return totals.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map {
            MeetingInsights.TalkTime(speakerId: $0.key, name: names[$0.key], seconds: $0.value, share: $0.value / all)
        }
    }
}

public enum AttendanceMatcher {
    /// Combines calendar invitees with who actually spoke. Invitees nobody matched are no-shows unless
    /// they declined (then they're simply absent); named voices not on the invite are added as guests.
    public static func reconcile(invitees: [Invitee], speakerNames: [String: String], talk: [MeetingInsights.TalkTime],
                                 minimumSeconds: Double = 5) -> [MeetingInsights.Attendee] {
        let spoke = Set(talk.filter { $0.seconds >= minimumSeconds }.map(\.speakerId))
        var bySpeaker: [String: [String]] = [:] // normalized name -> speaker ids
        for (speaker, name) in speakerNames where spoke.contains(speaker) { bySpeaker[normalize(name), default: []].append(speaker) }
        var used = Set<String>()
        var result: [MeetingInsights.Attendee] = invitees.map { invitee in
            let key = matchKey(invitee, in: bySpeaker.keys)
            let speakers = key.flatMap { bySpeaker[$0] } ?? []
            if let key { used.insert(key) }
            // The user's own microphone proves attendance even before voices are named.
            let attended = !speakers.isEmpty || invitee.isCurrentUser
            return MeetingInsights.Attendee(name: invitee.name, email: invitee.email, source: speakers.isEmpty ? .calendar : .both,
                                            attended: attended, speakerIds: speakers)
        }
        for (key, speakers) in bySpeaker where !used.contains(key) {
            let name = speakerNames[speakers[0]] ?? key
            result.append(.init(name: name, source: .transcript, attended: true, speakerIds: speakers))
        }
        return result
    }

    /// Invitees who neither attended nor declined.
    public static func noShows(_ attendees: [MeetingInsights.Attendee], invitees: [Invitee]) -> [MeetingInsights.Attendee] {
        let declined = Set(invitees.filter { $0.response == "declined" }.map { normalize($0.email ?? $0.name) })
        return attendees.filter { !$0.attended && $0.source == .calendar && !declined.contains(normalize($0.email ?? $0.name)) }
    }

    static func normalize(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Full name, then first name, then the email's local part ("priya.raman@" → "priya raman").
    static func matchKey<S: Sequence>(_ invitee: Invitee, in keys: S) -> String? where S.Element == String {
        let keys = Array(keys)
        let full = normalize(invitee.name)
        if keys.contains(full) { return full }
        let first = full.split(separator: " ").first.map(String.init) ?? full
        if let match = keys.first(where: { $0 == first || $0.split(separator: " ").first.map(String.init) == first }) { return match }
        if let local = invitee.email?.split(separator: "@").first {
            let fromEmail = normalize(local.replacingOccurrences(of: ".", with: " "))
            return keys.first { $0 == fromEmail || fromEmail.hasPrefix($0 + " ") }
        }
        return nil
    }
}

public enum AudioCueDetector {
    /// Finds long silences (gaps where neither track speaks), overlapping speech between different
    /// speakers, and loud or quiet stretches from per-second loudness samples (dBFS).
    public static func detect(_ transcript: InsightsTranscript, loudness: [Double] = [], silenceThreshold: Double = 8,
                              overlapThreshold: Double = 2) -> [AudioCue] {
        var cues: [AudioCue] = []
        let speech = transcript.entries.filter { $0.end > $0.start && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }.sorted { $0.start < $1.start }
        var coveredUntil = 0.0
        for entry in speech {
            if entry.start - coveredUntil >= silenceThreshold, coveredUntil > 0 {
                cues.append(AudioCue(kind: .silence, start: coveredUntil, end: entry.start, value: entry.start - coveredUntil))
            }
            coveredUntil = max(coveredUntil, entry.end)
        }
        let spans: [(who: String, start: Double, end: Double)] = transcript.turns.isEmpty
            ? speech.map { ($0.speakerId ?? $0.track, $0.start, $0.end) }
            : transcript.turns.filter { $0.end > $0.start }.sorted { $0.start < $1.start }.map { ($0.speakerId, $0.start, $0.end) }
        for (index, a) in spans.enumerated() {
            for b in spans[(index + 1)...] {
                if b.start >= a.end { break }
                guard a.who != b.who else { continue }
                let overlap = min(a.end, b.end) - b.start
                if overlap >= overlapThreshold { cues.append(AudioCue(kind: .overlap, start: b.start, end: b.start + overlap, value: overlap)) }
            }
        }
        if loudness.count >= 30 {
            let voiced = loudness.filter { $0 > -60 }.sorted()
            if !voiced.isEmpty {
                let median = voiced[voiced.count / 2]
                cues += stretches(loudness, where: { $0 - median >= 6 }, minimum: 10).map { AudioCue(kind: .loud, start: $0.0, end: $0.1, value: 6) }
                cues += stretches(loudness, where: { $0 > -60 && median - $0 >= 8 }, minimum: 20).map { AudioCue(kind: .quiet, start: $0.0, end: $0.1, value: -8) }
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    static func stretches(_ samples: [Double], where match: (Double) -> Bool, minimum: Int) -> [(Double, Double)] {
        var result: [(Double, Double)] = []
        var start: Int?
        for (second, value) in samples.enumerated() {
            if match(value) { start = start ?? second }
            else if let begin = start { if second - begin >= minimum { result.append((Double(begin), Double(second))) }; start = nil }
        }
        if let begin = start, samples.count - begin >= minimum { result.append((Double(begin), Double(samples.count))) }
        return result
    }
}
