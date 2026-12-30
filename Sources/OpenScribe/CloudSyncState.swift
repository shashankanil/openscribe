import CryptoKit
import Foundation
import OpenScribeContext

/// What this Mac remembers about its last sync. Holds ids, revisions and hashes, never text.
struct CloudSyncState: Codable, Sendable, Equatable {
    struct Entry: Codable, Sendable, Equatable {
        /// `CloudDocuments.fingerprint` of the local copy as last synced; empty if it never was.
        var hash: String
        var kind: String
        var createdAt: Date
        /// The server's revision this Mac last saw. Nil when uploaded without one (older app or server), 0 when the
        /// server doesn't have the document.
        var rev: Int?
        /// `CloudDocuments.contentHash` of the server's copy as last synced.
        var remote: String?
        /// The same hash for an upload whose reply hasn't been recorded. It recognizes our own write if the reply is lost.
        /// `Entry.tombstone` stands for a deletion.
        var sent: String?
        /// `CloudDocuments.bodyHash` of the same two versions. They tell a renamed day note from one with an edited text.
        var remoteBody: String?
        var sentBody: String?
        /// The note made here from another device's edit of this day note's text. Later edits go into it until this Mac
        /// uploads the day again: that takes the other device's text out of it, so the next edit no longer has it.
        var copy: Copy?
        /// The local `hash` the server refused. It isn't sent again until the document changes.
        var rejected: String?
        /// Someone deleted it on this Mac and the server doesn't know yet.
        var deleted: Bool?
        /// Deleted on another device but kept here, so it isn't uploaded again. For a day note this is
        /// `CloudDocuments.timelineStamp` at that moment: the day syncs again once it gets new entries.
        var kept: String?
        /// The server's spelling of the id and creation date, when they came from another device.
        var id: String?
        var created: String?

        struct Copy: Codable, Sendable, Equatable {
            var id: String
            /// `CloudDocuments.sha256` of the text put into it. Once it reads differently, it's left alone.
            var text: String
        }

        /// `sent` for a deletion.
        static let tombstone = "deleted"
        /// `hash` for a document the server has, whose local copy has to be uploaded.
        static let unsent = "unsent"

        init(hash: String, kind: String, createdAt: Date, rev: Int? = nil) {
            self.hash = hash
            self.kind = kind
            self.createdAt = createdAt
            self.rev = rev
        }

        /// Makes the local copy count as changed. A recording's download never replaces it, and the hash of a deleted
        /// document still tells whether the server has the text that was deleted.
        mutating func forgetHash() {
            if kind != ContextDocument.Kind.meeting.rawValue && deleted != true { hash = "" }
        }

        /// The server has it or may have it, so deleting it here deletes it there.
        var deletionTravels: Bool { kept == nil && !(rev == 0 && sent == nil) }

        /// The server has this document, so files can be attached to it.
        var onServer: Bool { (rev ?? 1) > 0 && kept == nil && !hash.isEmpty }
    }

    struct MediaEntry: Codable, Sendable, Equatable {
        /// `ContextAttachment.sourceStamp` when this was last handled.
        var stamp: String
        /// Empty when the file couldn't be prepared; it's retried once the source changes.
        var sha256: String
        var bytes: Int
    }

    /// Who the library was synced with. The email is hashed because only comparing it matters.
    struct Account: Codable, Sendable, Equatable {
        var id: String?
        var email: String?

        init(id: String?, email: String?) {
            self.id = id
            self.email = email.map { CloudDocuments.sha256($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
        }

        func matches(_ other: Account) -> Bool {
            if let id, let otherID = other.id { return id == otherID }
            return email != nil && email == other.email
        }

        /// The folders in `CloudLibrary/` that can hold this account's downloads, the one in use first. Without an id
        /// it's named after the address, and what's in there moves once the server sends an id.
        func folders(server: String) -> [String] {
            [id.map { "id:" + $0 }, email.map { "email:" + $0 }].compactMap { $0 }.map { CloudDocuments.sha256("\(server)\n\($0)") }
        }
    }

    var server: String
    var entries: [String: Entry] = [:]
    var lastSync: Date?
    /// Uploaded attachments by "documentID/attachmentID". Optional so older state files still load.
    var media: [String: MediaEntry]?
    var account: Account?
    /// The server's id for the cloud library that `cursor` and every `rev` belong to.
    var library: String?
    var cursor = 0
    /// Documents that were here before the account or server changed. They wait for the person's decision.
    var held: Set<String> = []
    /// The token arrived in a link from an older self-hosted server, so it's only used for uploading.
    var linkToken = false
    /// Names this Mac's own copies of edited day notes.
    var device = UUID().uuidString
    /// `CloudDownloads` folders with this account's documents: the one in use, then any that still have to be moved into
    /// it. Nil in a file from before accounts had folders.
    var downloads: [String]?

    init(server: String) { self.server = server }

    /// Whether anything was ever synced with `account`.
    var used: Bool { cursor > 0 || library != nil || !entries.isEmpty }

    private enum CodingKeys: String, CodingKey {
        case server, entries, lastSync, media, account, library, cursor, held, linkToken, device, downloads
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = try c.decode(String.self, forKey: .server)
        entries = try c.decodeIfPresent([String: Entry].self, forKey: .entries) ?? [:]
        lastSync = try c.decodeIfPresent(Date.self, forKey: .lastSync)
        media = try c.decodeIfPresent([String: MediaEntry].self, forKey: .media)
        account = try c.decodeIfPresent(Account.self, forKey: .account)
        library = try c.decodeIfPresent(String.self, forKey: .library)
        cursor = try c.decodeIfPresent(Int.self, forKey: .cursor) ?? 0
        held = try c.decodeIfPresent(Set<String>.self, forKey: .held) ?? []
        linkToken = try c.decodeIfPresent(Bool.self, forKey: .linkToken) ?? false
        device = try c.decodeIfPresent(String.self, forKey: .device) ?? UUID().uuidString
        downloads = try c.decodeIfPresent([String].self, forKey: .downloads)
    }

    // MARK: Changes

    /// Someone deleted a document on this Mac. Only this leads to a deletion in the cloud.
    mutating func markDeleted(_ key: String) {
        held.remove(key)
        guard var entry = entries[key] else { return }
        if !entry.deletionTravels {
            entries.removeValue(forKey: key) // The server doesn't have it.
        } else {
            entry.deleted = true
            entries[key] = entry
        }
    }

    /// The first answer that names the library. Revisions from uploads before it may belong to a library that has been
    /// deleted since, so documents that have one are compared again as if they had changed here: the same text settles,
    /// a different one keeps both. `remote` stays, to recognize what this Mac uploaded.
    mutating func adopt(library: String) {
        self.library = library
        for (key, entry) in entries where entry.rev != nil {
            cursor = 0
            entries[key]?.rev = nil
            entries[key]?.forgetHash()
        }
    }

    /// The cloud library was deleted and started over: forget every revision and keep every document. What's in the new
    /// one may be an old copy from another device, so nothing here counts as unchanged any more.
    mutating func startOver(library: String?) {
        self.library = library
        cursor = 0
        media = [:]
        for key in entries.keys {
            entries[key]?.rev = 0
            entries[key]?.remote = nil
            entries[key]?.remoteBody = nil
            entries[key]?.sent = nil
            entries[key]?.sentBody = nil
            entries[key]?.copy = nil
            entries[key]?.forgetHash()
        }
    }

    /// Documents this Mac synced that are gone without anyone deleting them, for example after an unreadable
    /// `notes.json`. Forgets them and starts the download over so the cloud's copies come back.
    mutating func forgetMissing(isHere: (String, Entry) -> Bool) {
        for (key, entry) in entries where entry.deleted != true && !isHere(key, entry) {
            entries.removeValue(forKey: key)
            if entry.kept == nil && entry.rev != 0 || entry.sent != nil { cursor = 0 }
        }
    }

    mutating func dropMedia(of key: String) {
        media = media?.filter { !$0.key.hasPrefix(key + "/") }
    }

    /// State for another account or server. Nothing that's already on this Mac uploads there by itself.
    func switched(server: String, account: Account?, existing: Set<String>) -> CloudSyncState {
        var next = CloudSyncState(server: server)
        next.account = account
        next.device = device
        next.linkToken = linkToken
        next.held = used ? held.union(existing) : held
        next.downloads = account?.folders(server: server) ?? []
        return next
    }

    // MARK: Files

    /// A file of its own: an older app sharing this profile would read downloaded documents in its
    /// `cloud-sync.json` as deleted here, and remove them from the cloud.
    static let fileName = ContextLibrary.cloudStateFile
    static let legacyFileName = "cloud-sync.json"
    /// `library` when there was a state file that couldn't be read.
    static let unreadable = "unreadable"

    static func load(root: URL, server: String) -> CloudSyncState {
        for name in [fileName, legacyFileName] {
            let url = root.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if let state = try? JSONDecoder().decode(CloudSyncState.self, from: Data(contentsOf: url)) { return state }
            // Unreadable: there was an account, but not which one.
            var state = CloudSyncState(server: server)
            state.library = unreadable
            return state
        }
        return CloudSyncState(server: server)
    }

    func save(root: URL) throws {
        try JSONEncoder().encode(self).write(to: root.appendingPathComponent(Self.fileName), options: .atomic)
    }
}
