import Foundation
import OpenScribeContext

/// A meeting recorded on another device, for reading. It has no recording here and never becomes a `MeetingRecord`,
/// so nothing that records, edits, summarizes, shares, deletes or uploads can take it.
struct RemoteMeeting: Identifiable, Sendable, Equatable {
    struct Line: Sendable, Equatable {
        var text: String
        var bullet = false
    }

    struct Section: Sendable, Equatable {
        var title: String
        var lines: [Line]
    }

    /// The server's id.
    let id: String
    let title: String
    let createdAt: Date
    let duration: TimeInterval
    /// Summary, action items and notes, whichever there are.
    let sections: [Section]
    /// The transcript in pieces that are quick to lay out. They share its storage.
    let passages: [Substring]
    let preview: String?
    private let document: ContextDocument

    init?(_ document: ContextDocument) {
        guard document.kind == .meeting, !document.deleted else { return nil }
        self.document = document
        id = document.id
        let title = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = title.isEmpty ? "Untitled meeting" : title
        createdAt = document.createdAt
        duration = document.durationSeconds
        var sections = Self.sections(document.summary ?? "", first: "Summary")
        let actions = document.actionItems.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        // A Mac puts the action items in the summary as well.
        let listed = sections.contains { $0.title.caseInsensitiveCompare("Action items") == .orderedSame && $0.lines.contains(where: \.bullet) }
        if !actions.isEmpty && !listed {
            // Whatever else the summary says there stays.
            let others = sections.filter { $0.title.caseInsensitiveCompare("Action items") == .orderedSame }
                .flatMap(\.lines).filter { !actions.contains($0.text) }
            sections.removeAll { $0.title.caseInsensitiveCompare("Action items") == .orderedSame }
            sections.append(Section(title: "Action items", lines: others + actions.map { Line(text: $0) }))
        }
        sections += Self.sections(document.body, first: "Notes")
        self.sections = sections
        passages = Self.passages(document.transcript ?? "")
        preview = (sections.lazy.compactMap(\.lines.first).first?.text ?? passages.first.map(String.init)).map { String($0.prefix(280)) }
    }

    func matches(_ query: String) -> Bool {
        title.localizedCaseInsensitiveContains(query) || document.body.localizedCaseInsensitiveContains(query)
            || document.summary?.localizedCaseInsensitiveContains(query) == true
            || document.actionItems.contains { $0.localizedCaseInsensitiveContains(query) }
            || document.transcript?.localizedCaseInsensitiveContains(query) == true
    }

    var markdown: String {
        var parts = ["# \(title)", createdAt.formatted(date: .long, time: .shortened)]
        for section in sections {
            let lines = section.lines.map { $0.bullet || section.title == "Action items" ? "- \($0.text)" : $0.text }
            parts.append((["## \(section.title)"] + (lines.isEmpty ? [] : [lines.joined(separator: "\n")])).joined(separator: "\n\n"))
        }
        if !passages.isEmpty { parts.append("## Transcript\n\n" + (document.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) }
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// Splits Markdown at its headings. Text before the first one goes under `first`. A heading with nothing below it stays.
    static func sections(_ markdown: String, first: String) -> [Section] {
        var sections = [Section(title: first, lines: [])]
        for raw in markdown.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let marks = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(marks), line.dropFirst(marks).first?.isWhitespace == true {
                sections.append(Section(title: line.dropFirst(marks).trimmingCharacters(in: .whitespaces), lines: []))
            } else if let mark = line.first, "-*•".contains(mark), line.dropFirst().first?.isWhitespace == true {
                var item = line.dropFirst().trimmingCharacters(in: .whitespaces)
                if ["[ ] ", "[x] ", "[X] "].contains(where: item.hasPrefix) { item = String(item.dropFirst(4)) }
                sections[sections.count - 1].lines.append(Line(text: item, bullet: true))
            } else {
                sections[sections.count - 1].lines.append(Line(text: line))
            }
        }
        if sections[0].lines.isEmpty { sections.removeFirst() }
        return sections
    }

    static func passages(_ transcript: String, limit: Int = 2_000) -> [Substring] {
        var passages: [Substring] = []
        var rest = transcript[...]
        while !rest.isEmpty {
            let end = rest.firstRange(of: "\n\n")
            var passage = rest[..<(end?.lowerBound ?? rest.endIndex)]
            rest = end.map { rest[$0.upperBound...] } ?? ""
            // Some transcripts are one long paragraph, which would take seconds to lay out.
            while let cut = passage.index(passage.startIndex, offsetBy: limit, limitedBy: passage.endIndex), cut < passage.endIndex {
                let end = passage[..<cut].lastIndex(where: \.isWhitespace).map(passage.index(after:)) ?? cut
                passages.append(passage[..<end])
                passage = passage[end...]
            }
            if passage.contains(where: { !$0.isWhitespace }) { passages.append(passage) }
        }
        return passages
    }
}

/// The current account's meetings in `CloudLibrary/`, read off the main thread when a sync changes them and kept in memory in between.
@MainActor
final class RemoteMeetings: ObservableObject {
    @Published private(set) var meetings: [RemoteMeeting] = []

    private struct File: Sendable {
        var modified: Date
        var size: Int
        /// Nil for a file that isn't a readable meeting. It stays on disk, and is read again once it changes.
        var meeting: RemoteMeeting?
    }

    private let root: URL
    private var files: [String: File] = [:]
    private var loading: Task<Void, Never>?
    private var loadAgain = false
    /// Counts the times another account's meetings became the current ones, to drop what was being read for the last one.
    private var switches = 0
    /// How many files were read, for tests.
    private(set) var filesRead = 0

    init(root: URL) { self.root = root }

    /// Another account is the current one: the last one's meetings go at once.
    func switchAccount() {
        switches += 1
        files = [:]
        if !meetings.isEmpty { meetings = [] }
        refresh()
    }

    func refresh() {
        guard loading == nil else { loadAgain = true; return }
        loading = Task { [weak self] in
            while let self {
                loadAgain = false
                let root = root, known = files, started = switches
                let result = await Task.detached(priority: .utility) { Self.load(root, known: known) }.value
                filesRead += result.read
                if started == switches {
                    files = result.files
                    if let meetings = result.meetings { self.meetings = meetings }
                }
                if !loadAgain { loading = nil; return }
            }
        }
    }

    /// Waits until everything asked for so far is loaded.
    func loaded() async { while let loading { await loading.value } }

    /// Reads only the files that changed. `meetings` is nil when none did.
    nonisolated private static func load(_ root: URL, known: [String: File]) -> (files: [String: File], meetings: [RemoteMeeting]?, read: Int) {
        var files: [String: File] = [:]
        var read = 0
        for url in CloudDownloads.files(in: root) {
            let name = url.path
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { continue }
            let modified = attributes[.modificationDate] as? Date ?? .distantPast, size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            if let file = known[name], file.modified == modified, file.size == size { files[name] = file; continue }
            read += 1
            let document = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ContextDocument.self, from: $0) }
            files[name] = File(modified: modified, size: size, meeting: document.flatMap(RemoteMeeting.init))
        }
        guard read > 0 || files.count != known.count else { return (files, nil, 0) }
        let meetings = files.values.compactMap(\.meeting).sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
        return (files, meetings, read)
    }
}

enum MeetingSelection: Hashable {
    case local(UUID)
    case remote(String)
}

/// One row of the Meetings list.
enum MeetingItem: Identifiable {
    case local(MeetingRecord)
    case remote(RemoteMeeting)

    var id: MeetingSelection {
        switch self {
        case let .local(record): .local(record.id)
        case let .remote(meeting): .remote(meeting.id)
        }
    }

    var createdAt: Date {
        switch self {
        case let .local(record): record.createdAt
        case let .remote(meeting): meeting.createdAt
        }
    }

    func matches(_ query: String) -> Bool {
        switch self {
        case let .local(record):
            record.title.localizedCaseInsensitiveContains(query) || record.transcript.localizedCaseInsensitiveContains(query)
                || (record.editedSummary ?? record.generatedSummary ?? "").localizedCaseInsensitiveContains(query)
                || (record.userNotes ?? "").localizedCaseInsensitiveContains(query)
        case let .remote(meeting): meeting.matches(query)
        }
    }
}

/// The Meetings list: recordings and other devices' meetings together, newest first.
struct MeetingListing {
    /// Everything, whatever the search.
    let items: [MeetingItem]
    let filtered: [MeetingItem]
    let groups: [(title: String, items: [MeetingItem])]

    init(local: [MeetingRecord], remote: [RemoteMeeting], search: String = "", now: Date = Date()) {
        let all = local.map(MeetingItem.local) + Self.visible(remote, local: local).map(MeetingItem.remote)
        items = all.enumerated().sorted {
            $0.element.createdAt == $1.element.createdAt ? $0.offset < $1.offset : $0.element.createdAt > $1.element.createdAt
        }.map(\.element)
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        filtered = query.isEmpty ? items : items.filter { $0.matches(query) }
        var groups: [(title: String, items: [MeetingItem])] = []
        for item in filtered {
            let title = Self.groupTitle(item.createdAt, now: now)
            if groups.last?.title == title { groups[groups.count - 1].items.append(item) } else { groups.append((title, [item])) }
        }
        self.groups = groups
    }

    /// A recording on this Mac wins over a downloaded copy of the same meeting.
    static func visible(_ remote: [RemoteMeeting], local: [MeetingRecord]) -> [RemoteMeeting] {
        guard !remote.isEmpty else { return [] }
        let ids = Set(local.map { $0.id.uuidString.lowercased() })
        return remote.filter { !ids.contains($0.id.lowercased()) }
    }

    private static func groupTitle(_ date: Date, now: Date) -> String {
        dayName(date, now: now) ?? date.formatted(.dateTime.month(.wide).year())
    }

    /// "Today", "Yesterday" or nil.
    static func dayName(_ date: Date, now: Date = Date()) -> String? {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        return calendar.date(byAdding: .day, value: -1, to: now).map { calendar.isDate(date, inSameDayAs: $0) } == true ? "Yesterday" : nil
    }
}
