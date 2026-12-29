import CryptoKit
import Foundation
import OpenScribeContext

/// One document from a download page. Kinds this version doesn't know keep their raw form.
struct ServerDocument: Sendable, Equatable {
    var id: String
    var rev: Int
    var deleted: Bool
    var kind: String
    var title: String
    var body: String
    var summary: String?
    var transcript: String?
    var actionItems: [String]
    var duration: Double
    var tags: [String]
    /// The creation date as the server wrote it; going through `Date` can lose a millisecond.
    var created: String
    /// The whole entry as JSON.
    var raw: Data

    var createdAt: Date { ContextDate.parse(created) ?? Date(timeIntervalSince1970: 0) }

    /// Notes hold text, a title and tags. Anything with more in it stays read-only.
    var isNote: Bool {
        kind == ContextDocument.Kind.note.rawValue && (summary ?? "").isEmpty && (transcript ?? "").isEmpty && actionItems.isEmpty
    }

    var content: String {
        CloudDocuments.contentHash(kind: kind, title: title, body: body, summary: summary, transcript: transcript,
                                   actionItems: actionItems, duration: duration, tags: tags)
    }

    /// Nothing new in it: exactly what this Mac last synced, or last sent without hearing back.
    func isOurs(_ entry: CloudSyncState.Entry) -> Bool {
        let content = content
        if content == entry.remote || content == entry.sent { return true }
        guard entry.remote == nil, !entry.hash.isEmpty, let kind = ContextDocument.Kind(rawValue: kind) else { return false }
        // Uploaded by an app that only kept a fingerprint of what it sent.
        let sent = ContextDocument(id: id, kind: kind, title: title, createdAt: entry.createdAt, updatedAt: entry.createdAt, body: body,
                                   summary: summary, transcript: transcript, actionItems: actionItems, durationSeconds: duration, tags: tags)
        return CloudDocuments.fingerprint(sent) == entry.hash
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty, let rev = json["rev"] as? Int, rev > 0,
              let raw = try? JSONSerialization.data(withJSONObject: json, options: .sortedKeys) else { return nil }
        self.id = id
        self.rev = rev
        self.raw = raw
        deleted = json["deleted"] as? Bool ?? false
        kind = json["kind"] as? String ?? "unknown"
        title = json["title"] as? String ?? ""
        body = json["body"] as? String ?? ""
        summary = json["summary"] as? String
        transcript = json["transcript"] as? String
        actionItems = json["actionItems"] as? [String] ?? []
        duration = json["durationSeconds"] as? Double ?? 0
        tags = json["tags"] as? [String] ?? []
        created = json["createdAt"] as? String ?? json["updatedAt"] as? String ?? ""
    }
}

struct ServerPage: Sendable {
    var documents: [ServerDocument]
    var cursor: Int
    var hasMore: Bool
    var library: String?

    /// Nil for a reply that doesn't follow docs/SYNC.md. One unreadable entry fails the page: moving the cursor
    /// past it would lose the document for good.
    init?(_ data: Data, since: Int) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = json["documents"] as? [[String: Any]], let cursor = json["cursor"] as? Int, cursor >= since,
              let hasMore = json["hasMore"] as? Bool, !(hasMore && cursor == since) else { return nil }
        let documents = list.compactMap(ServerDocument.init(json:))
        guard documents.count == list.count else { return nil }
        self.documents = documents
        self.cursor = cursor
        self.hasMore = hasMore
        library = (json["library"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// One entry of an upload.
struct CloudUpload: Encodable, Sendable {
    var key: String
    /// With the server's spelling of the id.
    var document: ContextDocument
    /// Local fingerprint and content hash of what's sent.
    var hash: String
    var content: String
    /// Nil for a server or session that can only take uploads.
    var baseRev: Int?
    var created: String?

    private enum CodingKeys: String, CodingKey { case createdAt, baseRev }

    func encode(to encoder: Encoder) throws {
        try document.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let created, !created.isEmpty { try c.encode(created, forKey: .createdAt) }
        try c.encodeIfPresent(baseRev, forKey: .baseRev)
    }
}

/// How notes and documents turn into each other, and the hashes that tell whether they changed.
enum CloudDocuments {
    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func sha256(_ text: String) -> String { sha256(Data(text.utf8)) }

    /// The same UUID every time for the same text.
    static func uuid(from text: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x50
        bytes[8] = bytes[8] & 0x3F | 0x80
        return NSUUID(uuidBytes: bytes) as UUID
    }

    /// Very long meetings are trimmed to fit a single stored row. Notes never are: a trimmed note edited on
    /// another device would come back and replace the full one.
    static func fitted(_ document: ContextDocument) -> ContextDocument {
        guard document.kind == .meeting else { return document }
        var document = document
        // The server counts three bytes for every UTF-16 unit of the whole document and takes up to 1.9 MB. This leaves some for ids and JSON.
        let rest = ([document.title, document.summary ?? ""] + document.actionItems + document.tags).reduce(0) { $0 + $1.utf16.count }
        let limit = max(0, 620_000 - rest), transcript = document.transcript ?? ""
        guard document.body.utf16.count + transcript.utf16.count > limit else { return document }
        document.body = cut(document.body, to: max(limit / 2, limit - transcript.utf16.count))
        let room = limit - document.body.utf16.count
        if transcript.utf16.count > room {
            document.transcript = cut(transcript, to: room) + "\n\n[Transcript trimmed for sync. The full text is on the Mac.]"
        }
        return document
    }

    private static func cut(_ text: String, to units: Int) -> String {
        guard text.utf16.count > units else { return text }
        let end = text.utf16.index(text.startIndex, offsetBy: units)
        return String(text[..<text.rangeOfComposedCharacterSequence(at: end).lowerBound])
    }

    /// A hash of everything except `updatedAt`, which changes on every sync. Tells whether the local copy changed.
    static func fingerprint(_ document: ContextDocument) -> String {
        var copy = document
        copy.updatedAt = copy.createdAt
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return sha256((try? encoder.encode(copy)) ?? Data())
    }

    /// A hash of the text alone, for comparing the server's copy with this Mac's: ids and dates are spelled
    /// differently on each device, and the Mac fills in a title and trims the ends of a note.
    static func contentHash(kind: String, title: String, body: String, summary: String?, transcript: String?,
                            actionItems: [String], duration: Double, tags: [String]) -> String {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields: [[String]] = [[kind, self.title(title, body: body), body, summary ?? "", transcript ?? "", "\(duration)"], actionItems, tags]
        return sha256((try? JSONEncoder().encode(fields)) ?? Data())
    }

    static func bodyHash(_ body: String) -> String { sha256(body.trimmingCharacters(in: .whitespacesAndNewlines)) }

    static func contentHash(_ document: ContextDocument) -> String {
        contentHash(kind: document.kind.rawValue, title: document.title, body: document.body, summary: document.summary,
                    transcript: document.transcript, actionItems: document.actionItems, duration: document.durationSeconds, tags: document.tags)
    }

    /// The title this Mac shows, which comes from the first line when there is none.
    static func title(_ title: String, body: String) -> String {
        VoiceNote(title: title, rawText: "", cleanedText: body, duration: 0).displayTitle
    }

    static func document(for note: VoiceNote) -> ContextDocument? {
        guard let data = try? JSONEncoder.whisperFlow.encode(note) else { return nil }
        return (try? ContextLibrary.noteDocument(from: data)) ?? nil
    }

    /// Identifies a day's entries whatever the time zone, which the document's text depends on.
    static func timelineStamp(_ note: VoiceNote) -> String {
        let entries = note.visibleCaptures.map { [$0.id.uuidString, $0.title, $0.text] }
        return sha256((try? JSONEncoder().encode(entries)) ?? Data())
    }

    static func local(_ note: VoiceNote) -> CloudMerge.Local? {
        document(for: note).map { CloudMerge.Local($0, owner: note.isDailyNote ? .timeline : .text) }
    }

    /// `<title> (copy from <device>)`, as SYNC.md names it, within the server's limit of 2,000 characters.
    static func copyTitle(_ title: String, device: String) -> String {
        let suffix = " (copy from \(device.prefix(100)))"
        var kept = title
        while kept.utf16.count + suffix.utf16.count > 2_000 { kept = String(kept.dropLast(max(1, (kept.utf16.count + suffix.utf16.count - 2_000) / 2))) }
        return kept + suffix
    }
}
