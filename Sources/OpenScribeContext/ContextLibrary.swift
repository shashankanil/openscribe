import Foundation

/// Read-only view of an OpenScribe profile as normalized `ContextDocument`s.
public struct ContextLibrary: Sendable {
    /// Extra per-meeting facts that are not part of the normalized document.
    public struct MeetingInfo: Equatable, Sendable {
        public var status: String
        /// Structured summary parts (decisions, action items with owner/due/status, topics). Local tools only.
        public var highlights: MeetingHighlights? = nil
        /// The user rewrote the summary by hand; it wins over `highlights` where they disagree.
        public var summaryEdited = false
        public init(status: String, highlights: MeetingHighlights? = nil, summaryEdited: Bool = false) {
            self.status = status; self.highlights = highlights; self.summaryEdited = summaryEdited
        }
    }

    public let root: URL
    /// All documents, newest first (by `createdAt`).
    public let documents: [ContextDocument]
    public let meetingInfo: [String: MeetingInfo]
    /// Text that is searchable but not part of the document body (e.g. text recognized in screenshots).
    public let searchExtras: [String: String]
    /// Screenshots and recordings by document id, oldest first.
    public let attachments: [String: [ContextAttachment]]
    /// Screenshots each note lists, by document id, whether or not their files are on disk.
    public let screenshotReferences: [String: Set<String>]
    /// Problems encountered while loading (unreadable files). Never fatal.
    public let warnings: [String]

    public init(root: URL, documents: [ContextDocument], meetingInfo: [String: MeetingInfo] = [:],
                searchExtras: [String: String] = [:], attachments: [String: [ContextAttachment]] = [:],
                screenshotReferences: [String: Set<String>] = [:], warnings: [String] = []) {
        self.screenshotReferences = screenshotReferences
        self.root = root
        self.documents = documents.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
        self.meetingInfo = meetingInfo
        self.searchExtras = searchExtras
        self.attachments = attachments
        self.warnings = warnings
    }

    /// The profile root: `$OPENSCRIBE_DATA_DIR` if set, else `~/Library/Application Support/WhisperFlow`.
    public static func defaultRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["OPENSCRIBE_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("WhisperFlow", isDirectory: true)
    }

    /// Loads every note and meeting under `root`. Missing files yield an empty library; unreadable
    /// files are skipped and reported in `warnings`.
    public static func load(root: URL) -> ContextLibrary {
        ContextLibraryCache(root: root).library()
    }

    /// What this Mac itself holds, for uploading: nothing downloaded from other devices' recordings, and notes
    /// whose text was cleared are included, so clearing a note isn't mistaken for losing it.
    public static func loadForSync(root: URL) -> ContextLibrary {
        ContextLibraryCache(root: root, forSync: true).library()
    }

    /// Meetings and other documents from other devices, one JSON file each, as the server sent them. Read-only.
    /// `CloudDownloads` finds the current account's.
    public static let cloudFolder = "CloudLibrary"
    /// The app's sync state, which says whose downloads are current.
    public static let cloudStateFile = "cloud-library.json"

    /// The document for one note in the shape `notes.json` stores it, exactly as `loadForSync` would produce it.
    public static func noteDocument(from data: Data) throws -> ContextDocument? {
        let note = try JSONDecoder().decode(StoredNote.self, from: data)
        return ContextNormalizer.document(for: note, fallbackDate: .distantPast, keepEmpty: true)?.document
    }

    /// The document for one local meeting, or nil when it's missing or unreadable.
    public static func meetingDocument(root: URL, id: String) -> ContextDocument? {
        ContextLibraryCache.meetingDocument(root: root, id: id)
    }

    public func document(id: String) -> ContextDocument? {
        let wanted = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return documents.first { $0.id == wanted } ?? documents.first { $0.id.caseInsensitiveCompare(wanted) == .orderedSame }
    }

    public func attachment(documentID: String, id: String) -> ContextAttachment? {
        guard let document = document(id: documentID) else { return nil }
        let wanted = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return attachments[document.id]?.first { $0.id.caseInsensitiveCompare(wanted) == .orderedSame }
    }
}

/// Reloads the profile from disk on demand, re-parsing only files whose modification date or size changed.
/// Not thread-safe; use from one thread (the stdio server is single-threaded).
public final class ContextLibraryCache {
    public let root: URL

    private struct Stamp: Equatable {
        var modified: Date
        var size: Int
    }

    private struct NotesEntry {
        var stamp: Stamp
        var documents: [ContextDocument]
        var extras: [String: String]
        var attachments: [String: [ContextAttachment]]
        var references: [String: Set<String>]
        var warning: String?
    }

    private struct MeetingEntry {
        var stamp: Stamp
        var insightsStamp: Stamp?
        var document: ContextDocument?
        var status: String
        var recording: ContextAttachment?
        var warning: String?
        var stored: StoredMeeting?
        var insights: StoredInsights?
    }

    private var notes: NotesEntry?
    private var meetings: [String: MeetingEntry] = [:]
    private var statuses: [String: (status: String, ticket: String?)] = [:]
    private var statusesStamp: Stamp?
    private var lastLibrary: ContextLibrary?
    private var lastSignature: [String: Stamp] = [:]
    private var lastIndex: SearchIndex?

    private let forSync: Bool
    private var cloudDocuments: [String: (stamp: Stamp, document: ContextDocument?)] = [:]

    public init(root: URL) {
        self.root = root
        forSync = false
    }

    init(root: URL, forSync: Bool) {
        self.root = root
        self.forSync = forSync
    }

    public func library() -> ContextLibrary {
        let fm = FileManager.default
        var signature: [String: Stamp] = [:]
        var warnings: [String] = []

        // Notes
        let notesURL = root.appendingPathComponent("notes.json")
        var noteDocuments: [ContextDocument] = []
        var extras: [String: String] = [:]
        var attachments: [String: [ContextAttachment]] = [:]
        if let stamp = Self.stamp(notesURL) {
            signature[notesURL.path] = stamp
            if notes?.stamp != stamp {
                notes = Self.loadNotes(notesURL, root: root, stamp: stamp, keepEmpty: forSync)
            }
            noteDocuments = notes?.documents ?? []
            extras = notes?.extras ?? [:]
            attachments = notes?.attachments ?? [:]
            if let warning = notes?.warning { warnings.append(warning) }
        } else {
            notes = nil
        }

        // Meetings
        let meetingsRoot = root.appendingPathComponent("Meetings", isDirectory: true)
        var seen = Set<String>()
        var meetingDocuments: [ContextDocument] = []
        var info: [String: ContextLibrary.MeetingInfo] = [:]
        let directories = (try? fm.contentsOfDirectory(at: meetingsRoot, includingPropertiesForKeys: nil)) ?? []
        // Action item status (ticked off, resolved later) and ticket links live in meeting memory.
        let memoryURL = root.appendingPathComponent("MeetingMemory/memory.json")
        let memoryStamp = Self.stamp(memoryURL)
        if let memoryStamp { signature[memoryURL.path] = memoryStamp }
        if memoryStamp != statusesStamp {
            statuses = memoryStamp == nil ? [:] : (StoredMemoryStatuses.load(memoryURL)?.byRef ?? [:])
            statusesStamp = memoryStamp
        }
        for directory in directories {
            guard let uuid = UUID(uuidString: directory.lastPathComponent) else { continue }
            let url = directory.appendingPathComponent("meeting.json")
            guard let stamp = Self.stamp(url) else { continue }
            let key = uuid.uuidString
            seen.insert(key)
            signature[url.path] = stamp
            let insightsURL = directory.appendingPathComponent("ai/insights.json")
            let insightsStamp = Self.stamp(insightsURL)
            if let insightsStamp { signature[insightsURL.path] = insightsStamp }
            if meetings[key]?.stamp != stamp {
                meetings[key] = Self.loadMeeting(url, directoryID: key, stamp: stamp)
            }
            if meetings[key]?.insightsStamp != insightsStamp {
                meetings[key]?.insightsStamp = insightsStamp
                meetings[key]?.insights = insightsStamp == nil ? nil : Self.loadInsights(insightsURL)
            }
            guard let entry = meetings[key] else { continue }
            if let warning = entry.warning { warnings.append(warning) }
            if let document = entry.document {
                meetingDocuments.append(document)
                info[document.id] = .init(status: entry.status, highlights: Self.highlights(entry, id: document.id, statuses: statuses),
                                          summaryEdited: entry.stored?.editedSummary != nil)
                if let recording = entry.recording { attachments[document.id] = [recording] }
            }
        }
        meetings = meetings.filter { seen.contains($0.key) }
        if !forSync {
            // A recording on this Mac always wins over a downloaded copy with the same id.
            let local = Set((noteDocuments + meetingDocuments).map { $0.id.lowercased() })
            meetingDocuments += downloadedDocuments(signature: &signature).filter { !local.contains($0.id.lowercased()) }
        }

        if let lastLibrary, signature == lastSignature { return lastLibrary }
        let library = ContextLibrary(root: root, documents: noteDocuments + meetingDocuments, meetingInfo: info,
                                     searchExtras: extras, attachments: attachments,
                                     screenshotReferences: notes?.references ?? [:], warnings: warnings)
        lastLibrary = library
        lastSignature = signature
        lastIndex = nil
        return library
    }

    /// The library plus a search index, rebuilt only when files changed.
    public func snapshot() -> (library: ContextLibrary, index: SearchIndex) {
        let library = library()
        if let lastIndex { return (library, lastIndex) }
        let index = SearchIndex(library: library)
        lastIndex = index
        return (library, index)
    }

    private func downloadedDocuments(signature: inout [String: Stamp]) -> [ContextDocument] {
        var current: [String: (stamp: Stamp, document: ContextDocument?)] = [:]
        // The app may be moving files between folders right now. Then look again.
        for _ in 0..<4 {
            current = [:]
            var moved = false
            for file in CloudDownloads.files(in: root) {
                guard let stamp = Self.stamp(file) else { moved = true; continue }
                if let known = cloudDocuments[file.path], known.stamp == stamp { current[file.path] = known; continue }
                guard let data = try? Data(contentsOf: file) else {
                    if Self.stamp(file) == nil { moved = true }
                    continue
                }
                // A kind this version doesn't know stays on disk for a later one and is skipped here.
                let document = try? JSONDecoder().decode(ContextDocument.self, from: data)
                current[file.path] = (stamp, document?.deleted == false ? document : nil)
            }
            if !moved { break }
        }
        cloudDocuments = current
        for (path, entry) in current { signature[path] = entry.stamp }
        return current.values.compactMap(\.document)
    }

    static func meetingDocument(root: URL, id: String) -> ContextDocument? {
        let url = root.appendingPathComponent("Meetings/\(id)/meeting.json")
        guard let stamp = stamp(url) else { return nil }
        return loadMeeting(url, directoryID: id, stamp: stamp).document
    }

    private static func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) != .typeDirectory else { return nil }
        return Stamp(modified: attributes[.modificationDate] as? Date ?? .distantPast,
                     size: (attributes[.size] as? NSNumber)?.intValue ?? 0)
    }

    private static func loadNotes(_ url: URL, root: URL, stamp: Stamp, keepEmpty: Bool) -> NotesEntry {
        do {
            let data = try Data(contentsOf: url)
            let notes = try JSONDecoder().decode(LossyArray<StoredNote>.self, from: data).elements
            var documents: [ContextDocument] = []
            var extras: [String: String] = [:]
            var attachments: [String: [ContextAttachment]] = [:]
            var references: [String: Set<String>] = [:]
            for note in notes {
                guard let normalized = ContextNormalizer.document(for: note, fallbackDate: stamp.modified, keepEmpty: keepEmpty) else { continue }
                documents.append(normalized.document)
                if !normalized.searchExtra.isEmpty { extras[normalized.document.id] = normalized.searchExtra }
                references[normalized.document.id] = Set((note.captures ?? []).filter { $0.isVisible && $0.entryKind == "screenshot" }.map(\.id))
                let screenshots = AttachmentScanner.screenshots(in: note, documentID: normalized.document.id, root: root)
                if !screenshots.isEmpty { attachments[normalized.document.id] = screenshots.sorted { $0.createdAt < $1.createdAt } }
            }
            return NotesEntry(stamp: stamp, documents: documents, extras: extras, attachments: attachments, references: references, warning: nil)
        } catch {
            return NotesEntry(stamp: stamp, documents: [], extras: [:], attachments: [:], references: [:],
                              warning: "Could not read \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private static func loadInsights(_ url: URL) -> StoredInsights? {
        guard let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(JSONValue.self, from: data),
              let readable = try? JSONEncoder().encode(SpeakerText.resolve(saved)) else { return nil }
        return try? JSONDecoder().decode(StoredInsights.self, from: readable)
    }

    /// The agent summary when it exists and the meeting isn't still being transcribed, else the
    /// language-model summary.
    private static func highlights(_ entry: MeetingEntry, id: String, statuses: [String: (status: String, ticket: String?)]) -> MeetingHighlights? {
        // The app deletes insights.json when the transcript is edited, so one that's present matches the transcript.
        if let insights = entry.insights {
            let highlights = MeetingHighlights.from(insights, meetingID: id, statuses: statuses)
            if !highlights.isEmpty { return highlights }
        }
        guard let stored = entry.stored, let summary = stored.summary else { return nil }
        return MeetingHighlights.from(summary, segments: stored.segments)
    }

    private static func loadMeeting(_ url: URL, directoryID: String, stamp: Stamp) -> MeetingEntry {
        do {
            let meeting = try JSONDecoder().decode(StoredMeeting.self, from: Data(contentsOf: url))
            // The app ignores a meeting whose id does not match its folder; do the same.
            if let id = meeting.id, id.caseInsensitiveCompare(directoryID) != .orderedSame {
                return MeetingEntry(stamp: stamp, document: nil, status: meeting.status, recording: nil,
                                    warning: "Skipped Meetings/\(directoryID): id does not match folder")
            }
            let document = ContextNormalizer.document(for: meeting, id: directoryID, modified: stamp.modified)
            let recording = AttachmentScanner.recording(meetingDirectory: url.deletingLastPathComponent(), documentID: directoryID,
                                                        status: meeting.status, title: document.title,
                                                        createdAt: document.createdAt, duration: meeting.duration)
            return MeetingEntry(stamp: stamp, document: document, status: meeting.status, recording: recording, warning: nil, stored: meeting)
        } catch {
            return MeetingEntry(stamp: stamp, document: nil, status: "", recording: nil,
                                warning: "Could not read Meetings/\(directoryID)/meeting.json: \(error.localizedDescription)")
        }
    }
}
