import Foundation
import OpenScribeContext

/// Decides what to do with one downloaded document: the table in docs/SYNC.md. Pure.
enum CloudMerge {
    /// How much of the local document another device may change.
    enum Owner: Equatable {
        /// A written note: its text, title and tags.
        case text
        /// A day note. Its text is generated from dictations, screenshots and meetings, so an edited text can't be put
        /// back into it. Other devices can change its title and tags only.
        case timeline
        /// A meeting recorded here. Read-only everywhere else.
        case recording
    }

    /// The document as it is on this Mac now.
    struct Local: Equatable {
        var hash: String
        var content: String
        var body: String
        var owner: Owner
        var title: String
        var tags: [String]

        init(hash: String, content: String, body: String, owner: Owner, title: String = "", tags: [String] = []) {
            self.hash = hash
            self.content = content
            self.body = body
            self.owner = owner
            self.title = title
            self.tags = tags
        }

        init(_ document: ContextDocument, owner: Owner) {
            let document = CloudDocuments.fitted(document)
            self.init(hash: CloudDocuments.fingerprint(document), content: CloudDocuments.contentHash(document), body: document.body, owner: owner,
                      title: document.title, tags: document.tags)
        }
    }

    enum Action: Equatable {
        /// This Mac already has this revision.
        case nothing
        /// Both sides say the same: note the revision.
        case synced
        /// Note the revision only. A local change or deletion is then uploaded on top of it.
        case keepLocal
        /// Store the server's copy.
        case takeServer
        /// The server's copy keeps the id, and the local text becomes a new note named as a copy.
        case keepBoth
        /// Forget it here.
        case deleteLocal
        /// The server deleted it, and the changed local text becomes a new note.
        case keepAsNew
        /// The server deleted it. It stays on this Mac and isn't uploaded again.
        case keepHere
        /// The server deleted a day note that has gone on since, or this Mac deleted a document and it was restored:
        /// upload it again.
        case revive
        /// Another device changed only a day note's title and tags: take those, and keep the text.
        case takeNames
        /// Another device edited a day note's text: that text becomes a note of its own, and the day stays as it is.
        case copyServer
    }

    static func decide(local: Local?, entry: CloudSyncState.Entry?, server: ServerDocument) -> Action {
        if let rev = entry?.rev, server.rev <= rev { return .nothing }
        let unchanged = local != nil && local?.hash == entry?.hash
        // Back to the synced text after an upload that may have arrived is a change too, and so is restoring a deleted note.
        let untouched = unchanged && entry?.deleted != true && (entry?.sent == nil || entry?.sent == local?.content)
        if server.deleted {
            guard let local else { return .deleteLocal }
            // Our own deletion, whose reply was lost.
            if entry?.deleted == true || entry?.sent == CloudSyncState.Entry.tombstone { return .revive }
            switch local.owner {
            case .text: return untouched ? .deleteLocal : .keepAsNew
            case .timeline: return unchanged || entry?.kept != nil ? .keepHere : .revive
            case .recording: return .keepHere
            }
        }
        if let local, local.content == server.content { return .synced }
        let ours = entry.map(server.isOurs) ?? false
        guard let local else { return ours && entry?.deleted == true ? .keepLocal : .takeServer }
        if ours { return .keepLocal }
        switch local.owner {
        case .recording: return .keepLocal
        case .text: return untouched ? .takeServer : .keepBoth
        case .timeline:
            let body = CloudDocuments.bodyHash(server.body)
            let sameText = body == CloudDocuments.bodyHash(local.body)
            if sameText && unchanged { return .takeServer }
            if body == entry?.remoteBody || body == entry?.sentBody { return .takeNames }
            guard sameText else { return .copyServer }
            if CloudDocuments.title(server.title, body: server.body) == local.title && server.tags == local.tags { return .keepLocal }
            // Without an earlier sync to compare with, there's no telling which title is newer: keep both.
            return (entry?.hash ?? "").isEmpty ? .copyServer : .takeNames
        }
    }
}

/// Applies a page of downloaded documents to copies of the notes and the sync state, so all of it can be saved in
/// order and nothing is half done. Pure: files and the network are the controller's job.
struct CloudApply {
    var notes: [VoiceNote]
    var state: CloudSyncState
    /// Meetings recorded on this Mac, by id. One that's there but unreadable is still a recording.
    var meetings: [String: CloudMerge.Local] = [:]
    let deviceName: String
    /// Changes to the read-only store: a document's JSON, or nil to remove it.
    private(set) var stored: [String: Data?] = [:]
    private(set) var notesChanged = false
    /// Notes deleted elsewhere whose changed text went on under a new id.
    private(set) var moved: [UUID: UUID] = [:]
    private var inserted = false

    init(notes: [VoiceNote], state: CloudSyncState, meetings: [String: CloudMerge.Local], deviceName: String) {
        self.notes = notes
        self.state = state
        self.meetings = meetings
        self.deviceName = deviceName
    }

    /// The local id for a server id. Other devices may write the same UUID in lower case, or not use UUIDs.
    static func key(for id: String, state: CloudSyncState) -> String {
        let derived = CloudDocuments.uuid(from: id).uuidString
        guard let key = UUID(uuidString: id)?.uuidString else { return derived }
        if let entry = state.entries[key], (entry.id ?? key) != id { return derived }
        return key
    }

    mutating func apply(_ page: [ServerDocument]) {
        page.forEach { apply($0) }
        if inserted { notes.sort { $0.lastCapturedAt > $1.lastCapturedAt } }
    }

    private mutating func apply(_ server: ServerDocument) {
        let key = Self.key(for: server.id, state: state)
        let id = UUID(uuidString: key)
        let index = notes.firstIndex { $0.id == id }
        let local = index.flatMap { CloudDocuments.local(notes[$0]) } ?? (index == nil ? meetings[key] : nil)
        let action = CloudMerge.decide(local: local, entry: state.entries[key], server: server)
        if action == .nothing { return }
        let wasHeld = state.held.remove(key) != nil // This account has the document too.
        if local?.owner == .recording { stored[server.id] = .some(nil) }
        switch action {
        case .nothing: break
        case .synced:
            record(server, key: key, hash: local?.hash ?? "")
        case .keepLocal:
            keep(server, key: key, local: local)
        case .takeServer:
            take(server, key: key, index: index)
        case .keepBoth:
            guard let index else { return }
            var copy = notes[index]
            copy.title = CloudDocuments.copyTitle(copy.displayTitle, device: deviceName)
            take(server, key: key, index: index)
            insertAsNew(copy, held: wasHeld)
        case .keepAsNew:
            guard let index else { return }
            let note = notes.remove(at: index)
            moved[note.id] = insertAsNew(note, held: wasHeld)
            forget(key)
        case .deleteLocal:
            if let index { notes.remove(at: index); notesChanged = true }
            forget(key)
            stored[server.id] = .some(nil)
        case .keepHere, .revive:
            var entry = state.entries[key] ?? .init(hash: local?.hash ?? "", kind: server.kind, createdAt: server.createdAt)
            entry.rev = server.rev
            entry.remote = nil
            entry.remoteBody = nil
            entry.sent = nil
            entry.sentBody = nil
            entry.copy = nil
            entry.deleted = nil
            if action == .revive {
                entry.hash = ""
                entry.kept = nil
            } else {
                entry.kept = entry.kept ?? index.map { CloudDocuments.timelineStamp(notes[$0]) } ?? ""
            }
            state.entries[key] = entry
            state.dropMedia(of: key) // The server removed the files with the document.
        case .copyServer:
            let copy = copyServer(server, key: key)
            keep(server, key: key, local: local)
            state.entries[key]?.copy = copy
        case .takeNames:
            guard let index, let local else { return }
            let entry = state.entries[key]
            // The text on the server is what this Mac sent last, and it has changed here since.
            let body = CloudDocuments.bodyHash(server.body)
            let ownUpload = body == entry?.sentBody && body != entry?.remoteBody
            takeNames(server, index: index)
            keep(server, key: key, local: local)
            state.entries[key]?.hash = entry?.hash == local.hash && !ownUpload
                ? CloudDocuments.local(notes[index])?.hash ?? "" : CloudSyncState.Entry.unsent
        }
    }

    private mutating func forget(_ key: String) {
        state.entries.removeValue(forKey: key)
        state.dropMedia(of: key)
    }

    private mutating func record(_ server: ServerDocument, key: String, hash: String) {
        var entry = CloudSyncState.Entry(hash: hash, kind: server.kind, createdAt: server.createdAt, rev: server.rev)
        entry.remote = server.content
        entry.remoteBody = CloudDocuments.bodyHash(server.body)
        entry.id = server.id
        entry.created = server.created
        state.entries[key] = entry
    }

    private mutating func keep(_ server: ServerDocument, key: String, local: CloudMerge.Local?) {
        var entry = state.entries[key] ?? .init(hash: "", kind: server.kind, createdAt: server.createdAt)
        // Our own upload arrived without a reply, and the text has gone back to the one synced before it: send that.
        if let local, entry.sent == server.content, entry.hash == local.hash { entry.hash = CloudSyncState.Entry.unsent }
        entry.rev = server.rev
        entry.remote = server.content
        entry.remoteBody = CloudDocuments.bodyHash(server.body)
        entry.sent = nil
        entry.sentBody = nil
        entry.kept = nil
        entry.id = server.id
        entry.created = server.created
        if local != nil { entry.deleted = nil }
        state.entries[key] = entry
    }

    private mutating func take(_ server: ServerDocument, key: String, index: Int?) {
        guard let index else {
            guard server.isNote, let id = UUID(uuidString: key) else {
                state.entries.removeValue(forKey: key)
                stored[server.id] = .some(server.raw)
                return
            }
            // notes.json keeps whole seconds; anything finer would look like a change after a restart.
            let created = Date(timeIntervalSince1970: server.createdAt.timeIntervalSince1970.rounded(.down))
            var note = VoiceNote(id: id, createdAt: created, title: server.title, rawText: "", cleanedText: server.body,
                                 duration: server.duration, source: "Note")
            note.tags = server.tags
            insert(note)
            stored[server.id] = .some(nil)
            record(server, key: key, hash: CloudDocuments.local(note)?.hash ?? "")
            return
        }
        // Only what the other device changed. Pinning, the original transcript and the rest stay.
        guard let current = CloudDocuments.document(for: notes[index]) else { return }
        takeNames(server, index: index)
        if server.body.trimmingCharacters(in: .whitespacesAndNewlines) != current.body { notes[index].editedText = server.body }
        record(server, key: key, hash: CloudDocuments.local(notes[index])?.hash ?? "")
    }

    private mutating func takeNames(_ server: ServerDocument, index: Int) {
        guard let current = CloudDocuments.document(for: notes[index]) else { return }
        if CloudDocuments.title(server.title, body: server.body) != current.title { notes[index].title = server.title }
        if server.tags != current.tags { notes[index].tags = server.tags }
        notesChanged = true
    }

    private mutating func insert(_ note: VoiceNote) {
        notes.append(note)
        notesChanged = true
        inserted = true
    }

    @discardableResult
    private mutating func insertAsNew(_ note: VoiceNote, held: Bool) -> UUID {
        var note = note
        note.id = UUID()
        note.source = "Note" // Loose dictations would be grouped into a day at the next launch.
        insert(note)
        if held { state.held.insert(note.id.uuidString) }
        return note.id
    }

    /// Puts another device's text of a day note into a note of its own: the one from its last edit if that still goes
    /// on from there, or a new one.
    private mutating func copyServer(_ server: ServerDocument, key: String) -> CloudSyncState.Entry.Copy {
        let text = CloudDocuments.sha256(server.body)
        if let copy = state.entries[key]?.copy, let index = notes.firstIndex(where: { $0.id.uuidString == copy.id }),
           CloudDocuments.sha256(notes[index].displayText) == copy.text {
            if copy.text != text {
                notes[index].editedText = server.body
                notesChanged = true
            }
            return .init(id: copy.id, text: text)
        }
        // The same id when a page is applied again after a crash.
        var id = CloudDocuments.uuid(from: "\(state.device):\(key):\(server.rev)")
        if notes.contains(where: { $0.id == id && $0.displayText == server.body }) { return .init(id: id.uuidString, text: text) }
        if state.entries[id.uuidString] != nil || notes.contains(where: { $0.id == id }) { id = UUID() }
        let title = CloudDocuments.copyTitle(CloudDocuments.title(server.title, body: server.body), device: "another device")
        var copy = VoiceNote(id: id, createdAt: Date(timeIntervalSince1970: server.createdAt.timeIntervalSince1970.rounded(.down)),
                             title: title, rawText: "", cleanedText: server.body, duration: 0, source: "Note")
        copy.tags = server.tags
        insert(copy)
        return .init(id: id.uuidString, text: text)
    }
}

/// Works out what to upload after a download. Pure.
enum CloudPlan {
    /// - Parameter twoWay: false for a session or server that can only take uploads; those get no `baseRev`.
    /// - Parameter isHere: whether a document is still on this Mac; it may have been deleted while `library` was read.
    static func uploads(library: ContextLibrary, state: inout CloudSyncState, twoWay: Bool, now: Date,
                        isHere: (String) -> Bool = { _ in true }, timelineStamp: (String) -> String? = { _ in nil }) -> [CloudUpload] {
        var uploads: [CloudUpload] = []
        var present = Set<String>()
        for original in library.documents where !original.deleted && isHere(original.id) {
            let key = original.id
            present.insert(key)
            if state.entries[key]?.deleted == true { state.entries[key]?.deleted = nil } // It's back, so it wasn't deleted.
            guard !state.held.contains(key) else { continue }
            var document = CloudDocuments.fitted(original)
            let entry = state.entries[key]
            if entry == nil && document.kind == .note && document.body.isEmpty && document.title == "Untitled note" { continue }
            if let kept = entry?.kept {
                guard let stamp = timelineStamp(key), stamp != kept else { continue }
                state.entries[key]?.hash = ""
                state.entries[key]?.kept = nil
            }
            let hash = CloudDocuments.fingerprint(document)
            // Changed since the server refused it.
            if let rejected = state.entries[key]?.rejected, rejected != hash { state.entries[key]?.rejected = nil }
            let current = state.entries[key]
            // After a download, a document without a revision isn't on the server (any more).
            let content = CloudDocuments.contentHash(document)
            // Nor can an uploading session find out whether something else it sent arrived.
            let unsure = twoWay ? (current?.rev ?? 0) == 0 : current?.sent.map { $0 != content } ?? false
            guard current?.hash != hash || unsure, current?.rejected != hash else { continue }
            document.id = current?.id ?? key
            // Older servers only take something newer than what they have, and local edits don't always move `updatedAt`.
            document.updatedAt = max(document.updatedAt, now)
            uploads.append(CloudUpload(key: key, document: document, hash: hash, content: content,
                                       baseRev: twoWay ? current?.rev ?? 0 : nil, created: current?.created))
        }
        for (key, entry) in state.entries.sorted(by: { $0.key < $1.key }) where entry.deleted == true && !present.contains(key) {
            if twoWay && (entry.rev ?? 0) == 0 {
                state.entries.removeValue(forKey: key)
                continue
            }
            let tombstone = ContextDocument(id: entry.id ?? key, kind: ContextDocument.Kind(rawValue: entry.kind) ?? .note, title: "",
                                            createdAt: entry.createdAt, updatedAt: now, deleted: true, body: "")
            uploads.append(CloudUpload(key: key, document: tombstone, hash: "", content: "", baseRev: twoWay ? entry.rev : nil, created: entry.created))
        }
        return uploads
    }

    /// Stays well inside the server's limits: 200 documents and 5 MB per request.
    static func batches(_ uploads: [CloudUpload]) -> [[CloudUpload]] {
        var batches: [[CloudUpload]] = []
        var current: [CloudUpload] = []
        var bytes = 0
        for item in uploads {
            let size = (try? JSONEncoder().encode(item).count) ?? 0
            if !current.isEmpty && (current.count >= 150 || bytes + size > 4_000_000) {
                batches.append(current); current = []; bytes = 0
            }
            current.append(item)
            bytes += size
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    enum Outcome: Equatable {
        case accepted(rev: Int?)
        case conflict(rev: Int)
        case refused
    }

    /// Notes that a batch is on its way, so a lost reply is recognized by the next download.
    static func willSend(_ batch: [CloudUpload], state: inout CloudSyncState) {
        for upload in batch {
            guard !upload.document.deleted else {
                state.entries[upload.key]?.sent = CloudSyncState.Entry.tombstone
                state.entries[upload.key]?.sentBody = nil
                continue
            }
            var entry = state.entries[upload.key]
                ?? .init(hash: "", kind: upload.document.kind.rawValue, createdAt: upload.document.createdAt, rev: 0)
            entry.sent = upload.content
            entry.sentBody = CloudDocuments.bodyHash(upload.document.body)
            entry.copy = nil
            state.entries[upload.key] = entry
        }
    }

    /// Records one reply on the entry as it is now: the document may have been deleted during the upload.
    static func record(_ upload: CloudUpload, outcome: Outcome, state: inout CloudSyncState) {
        guard var entry = state.entries[upload.key] else { return }
        switch outcome {
        case let .accepted(rev):
            if upload.document.deleted {
                state.entries.removeValue(forKey: upload.key)
                state.dropMedia(of: upload.key)
                return
            }
            // It wasn't on the server, so neither are its files.
            if upload.baseRev == 0 { state.dropMedia(of: upload.key) }
            entry.hash = upload.hash
            entry.remote = upload.content
            entry.remoteBody = CloudDocuments.bodyHash(upload.document.body)
            entry.sent = nil
            entry.sentBody = nil
            entry.rejected = nil
            entry.rev = rev
        case let .conflict(rev):
            guard upload.baseRev != nil else { return }
            // The server's copy may be behind the cursor if this Mac lost track of the document: read it again.
            if rev == 0 {
                entry.rev = 0
            } else if rev <= state.cursor || rev <= entry.rev ?? 0 {
                entry.rev = nil
                state.cursor = 0
            }
        case .refused:
            guard !upload.document.deleted else { return }
            entry.sent = nil
            entry.sentBody = nil
            entry.rejected = upload.hash
        }
        state.entries[upload.key] = entry
    }
}
