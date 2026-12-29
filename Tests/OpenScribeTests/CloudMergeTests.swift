import OpenScribeContext
import XCTest
@testable import OpenScribe

/// The table in docs/SYNC.md, row by row, without files or a network.
final class CloudMergeTests: XCTestCase {
    private typealias Entry = CloudSyncState.Entry

    private func server(_ body: String, rev: Int = 5, deleted: Bool = false, kind: String = "note", title: String = "T") -> ServerDocument {
        ServerDocument(json: ["id": "x", "rev": rev, "deleted": deleted, "kind": kind, "title": deleted ? "" : title,
                              "body": deleted ? "" : body, "createdAt": "2026-11-16T15:09:43.123Z"])!
    }

    private func local(_ body: String, hash: String, owner: CloudMerge.Owner = .text, title: String = "T") -> CloudMerge.Local {
        let kind = owner == .recording ? "meeting" : "note"
        return .init(hash: hash, content: server(body, kind: kind, title: title).content, body: body, owner: owner, title: title)
    }

    private func entry(_ body: String, hash: String = "base", rev: Int = 3, kind: String = "note") -> Entry {
        var entry = Entry(hash: hash, kind: kind, createdAt: Date(), rev: rev)
        entry.remote = server(body, kind: kind).content
        return entry
    }

    private func decide(_ local: CloudMerge.Local?, _ entry: Entry?, _ server: ServerDocument) -> CloudMerge.Action {
        CloudMerge.decide(local: local, entry: entry, server: server)
    }

    func testEveryRowForNotes() {
        XCTAssertEqual(decide(local("a", hash: "base"), entry("a"), server("b", rev: 3)), .nothing, "Already seen")
        XCTAssertEqual(decide(local("a", hash: "base"), entry("a"), server("b")), .takeServer, "changed | unchanged")
        XCTAssertEqual(decide(nil, nil, server("b")), .takeServer, "changed | absent")
        XCTAssertEqual(decide(local("b", hash: "new"), entry("a"), server("b")), .synced, "changed | same content")
        XCTAssertEqual(decide(local("b", hash: "new"), nil, server("b")), .synced, "Never synced, same content")
        XCTAssertEqual(decide(local("c", hash: "new"), entry("a"), server("b")), .keepBoth, "changed | different content")
        XCTAssertEqual(decide(local("c", hash: "new"), nil, server("b")), .keepBoth, "Never synced, different content")
        XCTAssertEqual(decide(local("a", hash: "base"), entry("a"), server("", deleted: true)), .deleteLocal, "deleted | unchanged")
        XCTAssertEqual(decide(local("c", hash: "new"), entry("a"), server("", deleted: true)), .keepAsNew, "deleted | changed")
        XCTAssertEqual(decide(nil, nil, server("", deleted: true)), .deleteLocal, "deleted | absent")
        var deleted = entry("a")
        deleted.deleted = true
        XCTAssertEqual(decide(nil, deleted, server("b")), .takeServer, "changed | deleted")
        XCTAssertEqual(decide(nil, deleted, server("a")), .keepLocal, "ours | deleted")
        XCTAssertEqual(decide(nil, entry("a"), server("a")), .takeServer, "Lost here without being deleted: it comes back")
        XCTAssertEqual(decide(local("c", hash: "new"), entry("a"), server("a")), .keepLocal, "last synced | changed")
        var sent = entry("a")
        sent.sent = server("b").content
        XCTAssertEqual(decide(local("c", hash: "new"), sent, server("b")), .keepLocal, "last sent | changed")
        sent.deleted = true
        XCTAssertEqual(decide(nil, sent, server("b")), .keepLocal, "last sent | deleted")
    }

    func testMeetingsRecordedHereAreNeverOverwrittenOrDeleted() {
        XCTAssertEqual(decide(local("a", hash: "base", owner: .recording), entry("a", kind: "meeting"), server("b", kind: "meeting")), .keepLocal)
        XCTAssertEqual(decide(local("c", hash: "new", owner: .recording), entry("a", kind: "meeting"), server("b", kind: "meeting")), .keepLocal)
        XCTAssertEqual(decide(local("c", hash: "new", owner: .recording), nil, server("b", kind: "meeting")), .keepLocal)
        for hash in ["base", "new"] {
            XCTAssertEqual(decide(local("a", hash: hash, owner: .recording), entry("a", kind: "meeting"), server("", deleted: true)), .keepHere)
        }
    }

    func testDayNotesTakeOnlyTitleAndTags() {
        XCTAssertEqual(decide(local("a", hash: "base", owner: .timeline), entry("a"), server("a", title: "Renamed")), .takeServer)
        XCTAssertEqual(decide(local("a", hash: "new", owner: .timeline), entry("z"), server("a", title: "Renamed")), .takeNames)
        XCTAssertEqual(decide(local("a", hash: "new", owner: .timeline), nil, server("a", title: "Renamed")), .copyServer, "Never synced: keep both titles")
        var known = entry("z")
        known.remoteBody = CloudDocuments.bodyHash("z")
        XCTAssertEqual(decide(local("a", hash: "new", owner: .timeline), known, server("z", title: "Renamed")), .takeNames, "Only the title changed there")
        XCTAssertEqual(decide(local("a", hash: "base", owner: .timeline), entry("a"), server("b")), .copyServer)
        XCTAssertEqual(decide(local("a", hash: "new", owner: .timeline), entry("z"), server("b")), .copyServer)
        XCTAssertEqual(decide(local("a", hash: "base", owner: .timeline), entry("a"), server("", deleted: true)), .keepHere)
        XCTAssertEqual(decide(local("a", hash: "new", owner: .timeline), entry("a"), server("", deleted: true)), .revive)
    }

    func testLegacyEntriesRecognizeWhatTheyUploaded() {
        let date = Date(timeIntervalSince1970: 1_790_000_000.123)
        let document = ContextDocument(id: "x", kind: .note, title: "T", createdAt: date, updatedAt: date, body: "a")
        let legacy = Entry(hash: CloudDocuments.fingerprint(document), kind: "note", createdAt: date)
        XCTAssertEqual(decide(.init(document, owner: .text), legacy, server("a")), .synced)
        XCTAssertEqual(decide(local("c", hash: "new"), legacy, server("a")), .keepLocal, "Edited here since the last upload")
        XCTAssertEqual(decide(.init(document, owner: .text), legacy, server("b")), .takeServer, "Edited elsewhere")
        XCTAssertEqual(decide(local("c", hash: "new"), legacy, server("b")), .keepBoth)
    }

    // MARK: Applying

    private func note(_ title: String, _ text: String, id: UUID = UUID()) -> VoiceNote {
        VoiceNote(id: id, createdAt: Date(timeIntervalSince1970: 1_790_000_000), title: title, rawText: "", cleanedText: text, duration: 0, source: "Note")
    }

    private func document(_ id: String, _ body: String, rev: Int, title: String = "T", tags: [String] = []) -> ServerDocument {
        ServerDocument(json: ["id": id, "rev": rev, "kind": "note", "title": title, "body": body, "tags": tags,
                              "createdAt": "2026-11-16T15:09:43.123Z"])!
    }

    func testRemoteEditKeepsWhatADocumentCannotHold() throws {
        var mine = note("", "First line\nsecond", id: UUID())
        mine.isPinned = true
        mine.rawText = "original transcript"
        mine.sourceApplication = "Notes"
        let key = mine.id.uuidString
        var work = CloudApply(notes: [mine], state: .init(server: "s"), meetings: [:], deviceName: "Mac")
        work.state.entries[key] = .init(hash: CloudDocuments.local(mine)!.hash, kind: "note", createdAt: mine.createdAt, rev: 1)
        work.apply([document(key, "First line\nedited", rev: 2, title: "First line", tags: ["x"])])
        let after = try XCTUnwrap(work.notes.first)
        XCTAssertEqual(after.displayText, "First line\nedited")
        XCTAssertEqual(after.tags, ["x"])
        XCTAssertEqual(after.title, "", "A title the Mac made up from the first line doesn't become a real one")
        XCTAssertTrue(after.isPinned)
        XCTAssertEqual(after.rawText, "original transcript")
        XCTAssertEqual(after.sourceApplication, "Notes")
        XCTAssertEqual(work.state.entries[key]?.hash, CloudDocuments.local(after)?.hash, "Applying it isn't a local change")
    }

    func testLowerCaseAndForeignIdsUploadUnderTheServersSpelling() throws {
        let lower = UUID().uuidString.lowercased()
        var work = CloudApply(notes: [], state: .init(server: "s"), meetings: [:], deviceName: "Mac")
        work.apply([document(lower, "one", rev: 1), document("not-a-uuid", "two", rev: 2)])
        XCTAssertEqual(work.notes.count, 2)
        for index in work.notes.indices { work.notes[index].editedText = "edited \(index)" }
        let documents = work.notes.compactMap(CloudDocuments.document(for:))
        var state = work.state
        let uploads = CloudPlan.uploads(library: ContextLibrary(root: URL(fileURLWithPath: "/tmp"), documents: documents),
                                        state: &state, twoWay: true, now: Date())
        XCTAssertEqual(Set(uploads.map(\.document.id)), [lower, "not-a-uuid"])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(uploads[0])) as? [String: Any])
        XCTAssertEqual(json["createdAt"] as? String, "2026-11-16T15:09:43.123Z", "The original date survives to the millisecond")
        XCTAssertEqual(json["baseRev"] as? Int, uploads[0].baseRev)
        XCTAssertNotNil(json["baseRev"])
    }

    func testDayNoteEditMakesOneCopyThatFollowsLaterEdits() throws {
        var day = note("Day", "")
        day.appendCaptures([NoteCapture(id: UUID(), createdAt: day.createdAt, title: "", rawText: "hi", text: "hi", duration: 2, kind: .dictation)])
        day.captures = day.captures ?? []
        let key = day.id.uuidString
        var work = CloudApply(notes: [day], state: .init(server: "s"), meetings: [:], deviceName: "Mac")
        work.state.entries[key] = .init(hash: CloudDocuments.local(day)!.hash, kind: "note", createdAt: day.createdAt, rev: 1)
        work.apply([document(key, "edited on a phone", rev: 2, title: "Day")])
        XCTAssertEqual(work.notes.count, 2)
        let copy = try XCTUnwrap(work.notes.first { !$0.isDailyNote })
        XCTAssertEqual(copy.title, "Day (copy from another device)")
        XCTAssertEqual(work.notes.first(where: \.isDailyNote), day, "The day itself is untouched")
        // The copy was uploaded; another edit arrives.
        work.state.entries[copy.id.uuidString] = .init(hash: CloudDocuments.local(copy)!.hash, kind: "note", createdAt: copy.createdAt, rev: 3)
        work.apply([document(key, "edited again", rev: 4, title: "Day")])
        XCTAssertEqual(work.notes.count, 2)
        XCTAssertEqual(work.notes.first { !$0.isDailyNote }?.displayText, "edited again")
        // And the day isn't pushed back until it changes here, so two Macs can't argue over it.
        var state = work.state
        let uploads = CloudPlan.uploads(library: ContextLibrary(root: URL(fileURLWithPath: "/tmp"), documents: [CloudDocuments.document(for: day)!]),
                                        state: &state, twoWay: true, now: Date())
        XCTAssertTrue(uploads.isEmpty)
    }

    func testDeletionDuringUploadIsSentNext() {
        var state = CloudSyncState(server: "s")
        let document = ContextDocument(id: "a", kind: .note, title: "T", createdAt: Date(), updatedAt: Date(), body: "x")
        let library = ContextLibrary(root: URL(fileURLWithPath: "/tmp"), documents: [document])
        let uploads = CloudPlan.uploads(library: library, state: &state, twoWay: true, now: Date())
        CloudPlan.willSend(uploads, state: &state)
        state.markDeleted("a")
        CloudPlan.record(uploads[0], outcome: .accepted(rev: 9), state: &state)
        // The library was read before the deletion.
        let next = CloudPlan.uploads(library: library, state: &state, twoWay: true, now: Date(), isHere: { _ in false })
        XCTAssertEqual(next.map(\.document.deleted), [true])
        XCTAssertEqual(next.first?.baseRev, 9)
    }

    func testCopyTitlesFitTheServersLimit() {
        XCTAssertEqual(CloudDocuments.copyTitle("Plan", device: "Mac"), "Plan (copy from Mac)")
        let long = CloudDocuments.copyTitle(String(repeating: "👩‍💻", count: 1_000), device: "Mac")
        XCTAssertLessThanOrEqual(long.utf16.count, 2_000)
        XCTAssertTrue(long.hasSuffix(" (copy from Mac)"))
    }

    func testPagesThatDontFollowTheContractAreRefused() {
        XCTAssertNil(ServerPage(Data(#"{"documents":[{"id":"a"}],"cursor":4,"hasMore":false}"#.utf8), since: 0), "An entry without a revision")
        XCTAssertNil(ServerPage(Data(#"{"documents":[],"cursor":4,"hasMore":true}"#.utf8), since: 4), "Would never end")
        XCTAssertNil(ServerPage(Data(#"{"documents":[],"cursor":3,"hasMore":false}"#.utf8), since: 4))
        XCTAssertNotNil(ServerPage(Data(#"{"documents":[],"cursor":4,"hasMore":false,"new":1}"#.utf8), since: 4))
    }
}
