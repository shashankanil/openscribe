import OpenScribeContext
import SwiftUI
import XCTest
@testable import OpenScribe

/// The rows and messages about sync, without an app.
final class CloudSyncStatusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func status(_ access: CloudSyncController.Access = .twoWay) -> CloudSyncStatus {
        CloudSyncStatus(email: "you@example.com", access: access, documentCount: 128, lastSync: now.addingTimeInterval(-120))
    }

    func testAnOldSessionAsksToSignInAgain() {
        var status = status(.uploadOnly(.signInAgain))
        XCTAssertEqual(status.signInAgain, .init(title: "Sign in again to get notes from your other devices",
                                                 detail: "you@example.com. This Mac is still uploading; it can’t download until you sign in."))
        XCTAssertEqual(status.syncDetail(now: now), "Uploading only · 128 in the cloud · synced 2 minutes ago")
        status.enabled = false
        XCTAssertEqual(status.signInAgain?.detail, "you@example.com. This Mac can’t download until you sign in.")
        XCTAssertEqual(status.syncDetail(now: now), "Paused. Turn on to upload changes automatically.")
    }

    func testAnOlderServerOnlySaysThatItUploads() {
        let status = status(.uploadOnly(.olderServer))
        XCTAssertNil(status.signInAgain)
        XCTAssertEqual(status.syncDetail(now: now), "Uploading only · 128 in the cloud · synced 2 minutes ago")
    }

    func testSyncDetail() {
        var status = status()
        XCTAssertNil(status.signInAgain)
        XCTAssertEqual(status.syncDetail(now: now), "128 in the cloud · synced 2 minutes ago")
        status.lastSync = now.addingTimeInterval(-3)
        XCTAssertEqual(status.syncDetail(now: now), "128 in the cloud · synced just now")
        status.documentCount = nil
        XCTAssertEqual(status.syncDetail(now: now), "Synced just now")
        status.lastSync = nil
        XCTAssertEqual(status.syncDetail(now: now), "Not synced yet")
        status.syncing = true
        XCTAssertEqual(status.syncDetail(now: now), "Syncing…")
        status.mediaProgress = "Uploading a file"
        XCTAssertEqual(status.syncDetail(now: now), "Uploading a file…")
        status.enabled = false
        XCTAssertEqual(status.syncDetail(now: now), "Paused. Turn on to upload and download changes automatically.")
    }

    func testHeldDocuments() {
        var status = status()
        XCTAssertNil(status.heldNotice)
        status.held = .init(notes: 100, meetings: 28)
        XCTAssertNil(status.heldNotice, "Never without the account's name")
        status.heldAccount = "work@example.com"
        XCTAssertEqual(status.heldNotice, .init(title: "128 notes and meetings are only on this Mac",
            detail: "They were here before you signed in to this account. Add them to work@example.com, or leave them on this Mac."))
        status.held = .init(notes: 1)
        XCTAssertEqual(status.heldNotice, .init(title: "1 note is only on this Mac",
            detail: "It was here before you signed in to this account. Add it to work@example.com, or leave it on this Mac."))
        status.held = .init(meetings: 1)
        XCTAssertEqual(status.heldNotice?.title, "1 meeting is only on this Mac")
        status.held = .init(notes: 3)
        XCTAssertEqual(status.heldNotice?.title, "3 notes are only on this Mac")
    }

    func testRefusedDocuments() {
        var status = status()
        XCTAssertNil(status.refusedNotice)
        status.refused = .init(meetings: 1)
        status.firstRefusedTitle = "Annual planning, day 1"
        XCTAssertEqual(status.refusedNotice, .init(title: "1 meeting is too long to sync",
            detail: "“Annual planning, day 1” is still safe on this Mac. Everything else is syncing."))
        status.refused = .init(notes: 1, meetings: 2)
        XCTAssertEqual(status.refusedNotice, .init(title: "3 notes and meetings are too long to sync",
            detail: "“Annual planning, day 1” and 2 more are still safe on this Mac. Everything else is syncing."))
        status.failed = true
        XCTAssertEqual(status.refusedNotice?.detail, "“Annual planning, day 1” and 2 more are still safe on this Mac.")
        status.failed = false
        status.held = .init(notes: 1)
        status.heldAccount = "work@example.com"
        XCTAssertEqual(status.refusedNotice?.detail, "“Annual planning, day 1” and 2 more are still safe on this Mac.", "Something else isn't syncing")
        status.firstRefusedTitle = String(repeating: "t", count: 2_001)
        XCTAssertLessThan(status.refusedNotice!.detail.count, 130)
        status.enabled = false
        XCTAssertNil(status.refusedNotice)
    }

    func testDeleteMessages() {
        XCTAssertEqual(DeleteMessage.note(isDay: false, synced: true), "This deletes the note from this Mac and your other synced devices.")
        XCTAssertEqual(DeleteMessage.note(isDay: false, synced: false), "This permanently removes the note from this Mac.")
        XCTAssertTrue(DeleteMessage.note(isDay: true, synced: true).contains("your other synced devices"))
        XCTAssertEqual(DeleteMessage.note(isDay: true, synced: false),
                       "This removes every dictation, screenshot, and entry from this day. Linked meetings are kept.")
        XCTAssertEqual(DeleteMessage.allNotes(count: 94, synced: 94),
                       "This deletes 94 notes from this Mac and your other synced devices. Meetings and provider keys are kept.")
        XCTAssertEqual(DeleteMessage.allNotes(count: 1, synced: 1),
                       "This deletes 1 note from this Mac and your other synced devices. Meetings and provider keys are kept.")
        XCTAssertEqual(DeleteMessage.allNotes(count: 94, synced: 90),
                       "This deletes 94 notes from this Mac, and 90 of them from your other synced devices. Meetings and provider keys are kept.")
        XCTAssertEqual(DeleteMessage.allNotes(count: 94, synced: 0), "This permanently removes your local notes. Meetings and provider keys are kept.")
    }

    func testMinutes() {
        XCTAssertEqual([5, 89, 1_440, 3_600, 4_000, Double.infinity].map(FlowFormat.minutes), ["1 min", "1 min", "24 min", "1 hr", "1 hr 7 min", "1 min"])
    }
}

/// Meetings from other devices: reading their files, and the list they share with recordings.
@MainActor
final class RemoteMeetingTests: XCTestCase {
    private var root: URL!
    private var folder: URL { root.appendingPathComponent(ContextLibrary.cloudFolder + "/one") }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-remote-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"server":"https://cloud.test","account":{"id":"one"},"downloads":["one"]}"#.utf8).write(to: root.appendingPathComponent(CloudSyncState.fileName))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func document(_ title: String, id: String = UUID().uuidString, at date: Date = Date(), summary: String? = nil,
                          transcript: String? = nil, actions: [String] = [], body: String = "") -> ContextDocument {
        ContextDocument(id: id, kind: .meeting, title: title, createdAt: date, updatedAt: date, body: body, summary: summary,
                        transcript: transcript, actionItems: actions, durationSeconds: 1_440)
    }

    private func save(_ document: ContextDocument) throws {
        try JSONEncoder().encode(document).write(to: folder.appendingPathComponent(CloudDocuments.sha256(document.id) + ".json"))
    }

    private func record(_ title: String, at date: Date) -> MeetingRecord {
        var record = MeetingRecord(title: title, settings: AppSettings())
        record.createdAt = date
        return record
    }

    func testUnreadableFilesAreSkippedAndKept() async throws {
        try save(document("Fine"))
        let broken = folder.appendingPathComponent("broken.json"), kind = folder.appendingPathComponent("future.json")
        try Data("{ not json".utf8).write(to: broken)
        try Data(#"{"id":"x","kind":"whiteboard","createdAt":"2026-11-16T15:09:43Z"}"#.utf8).write(to: kind)
        var note = document("Note with a summary", summary: "s")
        note.kind = .note
        try save(note)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder.json"), withIntermediateDirectories: true)
        let remote = RemoteMeetings(root: root)
        remote.refresh()
        await remote.loaded()
        XCTAssertEqual(remote.meetings.map(\.title), ["Fine"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kind.path))

        try JSONEncoder().encode(document("Repaired")).write(to: broken)
        remote.refresh()
        await remote.loaded()
        XCTAssertEqual(Set(remote.meetings.map(\.title)), ["Fine", "Repaired"])
    }

    func testOnlyChangedFilesAreReadAgain() async throws {
        let documents = (0..<20).map { document("Meeting \($0)") }
        try documents.forEach(save)
        let remote = RemoteMeetings(root: root)
        remote.refresh()
        XCTAssertTrue(remote.meetings.isEmpty, "Nothing is read on the main thread")
        remote.refresh() // Asked again halfway.
        await remote.loaded()
        XCTAssertEqual(remote.meetings.count, 20)
        XCTAssertEqual(remote.filesRead, 20)
        var published = 0
        let subscription = remote.$meetings.dropFirst().sink { _ in published += 1 }
        remote.refresh()
        await remote.loaded()
        XCTAssertEqual(remote.filesRead, 20)
        XCTAssertEqual(published, 0, "No redraw when nothing changed")
        var changed = documents[3]
        changed.title = "Renamed since"
        try save(changed)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(CloudDocuments.sha256(documents[4].id) + ".json"))
        remote.refresh()
        await remote.loaded()
        XCTAssertEqual(remote.filesRead, 21)
        XCTAssertEqual(remote.meetings.count, 19)
        XCTAssertEqual(published, 1)
        subscription.cancel()
    }

    func testNoFolderIsNoMeetings() async throws {
        try FileManager.default.removeItem(at: folder)
        let remote = RemoteMeetings(root: root)
        remote.refresh()
        await remote.loaded()
        XCTAssertTrue(remote.meetings.isEmpty)
    }

    func testListMixesBothByDateAndSearchesBoth() throws {
        let now = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let weekly = record("Weekly review", at: now.addingTimeInterval(-7_200)), design = record("Design catch-up", at: yesterday)
        let supplier = try XCTUnwrap(RemoteMeeting(document("Supplier call", at: now.addingTimeInterval(-3_600), summary: "## Summary\n\nDelivery moves",
                                                            transcript: "[00:01] Ann\nThe zebra crossing", actions: ["Send the order"], body: "bring samples")))
        let old = try XCTUnwrap(RemoteMeeting(document("Old one", at: now.addingTimeInterval(-90 * 86_400))))
        // The same meeting as a recording here, in another device's spelling.
        let copy = try XCTUnwrap(RemoteMeeting(document("Copy", id: weekly.id.uuidString.lowercased(), at: now)))

        let listing = MeetingListing(local: [weekly, design], remote: [copy, supplier, old], now: now)
        XCTAssertEqual(listing.items.map(\.id), [.remote(supplier.id), .local(weekly.id), .local(design.id), .remote(old.id)])
        XCTAssertEqual(listing.groups.map(\.title).prefix(2), ["Today", "Yesterday"])
        XCTAssertEqual(listing.groups.map(\.items.count), [2, 1, 1])
        for query in ["supplier", "DELIVERY", "zebra", "the order", "samples", "  zebra "] {
            XCTAssertEqual(MeetingListing(local: [weekly, design], remote: [supplier, old], search: query).filtered.map(\.id), [.remote(supplier.id)], query)
        }
        XCTAssertEqual(MeetingListing(local: [weekly, design], remote: [supplier, old], search: "weekly").filtered.map(\.id), [.local(weekly.id)])
        XCTAssertTrue(MeetingListing(local: [weekly], remote: [supplier], search: "nothing").filtered.isEmpty)
    }

    func testDetailText() throws {
        // As a phone writes it.
        let phone = try XCTUnwrap(RemoteMeeting(document("  ", summary: "Delivery moves.\nThe price holds.", transcript: "one\n\ntwo", actions: ["Send the order", " "], body: "mine")))
        XCTAssertEqual(phone.title, "Untitled meeting")
        XCTAssertEqual(phone.sections, [.init(title: "Summary", lines: [.init(text: "Delivery moves."), .init(text: "The price holds.")]),
                                        .init(title: "Action items", lines: [.init(text: "Send the order")]),
                                        .init(title: "Notes", lines: [.init(text: "mine")])])
        XCTAssertEqual(phone.passages, ["one", "two"])
        XCTAssertEqual(phone.preview, "Delivery moves.")
        for text in ["# Untitled meeting", "Delivery moves.", "- Send the order", "## Notes\n\nmine", "## Transcript\n\none\n\ntwo"] {
            XCTAssertTrue(phone.markdown.contains(text), text)
        }
        // As a Mac writes it, with the action items in the summary too.
        let mac = try XCTUnwrap(RemoteMeeting(document("M", summary: "## Summary\n\n- Blue [00:12]\n\n## Decisions\n\nNone identified.\n\n### Action items\n- [ ] Ship it", actions: ["Ship it"])))
        XCTAssertEqual(mac.sections, [.init(title: "Summary", lines: [.init(text: "Blue [00:12]", bullet: true)]),
                                      .init(title: "Decisions", lines: [.init(text: "None identified.")]),
                                      .init(title: "Action items", lines: [.init(text: "Ship it", bullet: true)])])
        // Nothing written is left out: headings with nothing below them, and what a summary says besides the action items.
        let sparse = try XCTUnwrap(RemoteMeeting(document("S", summary: "## Risks\n\n### Budget\nTight.\n\n## Action items\nNobody owns the venue yet.\nShip it",
                                                           actions: ["Ship it"], body: "## Buy milk")))
        XCTAssertEqual(sparse.sections, [.init(title: "Risks", lines: []), .init(title: "Budget", lines: [.init(text: "Tight.")]),
                                         .init(title: "Action items", lines: [.init(text: "Nobody owns the venue yet."), .init(text: "Ship it")]),
                                         .init(title: "Buy milk", lines: [])])
        XCTAssertEqual(sparse.preview, "Tight.")
        XCTAssertTrue(sparse.markdown.contains("## Risks\n\n## Budget\n\nTight."))
        XCTAssertTrue(sparse.markdown.hasSuffix("## Buy milk\n"))
        let empty = try XCTUnwrap(RemoteMeeting(document("Empty")))
        XCTAssertTrue(empty.sections.isEmpty && empty.passages.isEmpty)
        XCTAssertNil(empty.preview)
        var deleted = document("Gone")
        deleted.deleted = true
        XCTAssertNil(RemoteMeeting(deleted))
    }

    func testLongParagraphsAreCutWithoutLosingText() {
        let text = String(repeating: "word and ", count: 5_000) + "\n\n" + String(repeating: "x", count: 4_500)
        let passages = RemoteMeeting.passages(text)
        XCTAssertTrue(passages.allSatisfy { $0.count <= 2_000 })
        XCTAssertEqual(passages.joined(), text.replacingOccurrences(of: "\n\n", with: ""))
        XCTAssertEqual(RemoteMeeting.passages(""), [])
    }
}

/// The same states from a whole sync against the stand-in server, and pictures of the screens they lead to.
@MainActor
final class CloudScreensTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private var cloud: FakeCloud { FakeCloud.shared }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-screens-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "openscribe-screens-\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        FakeCloud.shared = FakeCloud()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    private func start(signedIn: Bool = true, enabled: Bool = true) throws -> (AppController, CloudSyncController) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeCloudProtocol.self]
        let app = AppController(rootURL: root)
        let sync = CloudSyncController(dataRoot: root, session: URLSession(configuration: configuration), defaults: defaults)
        app.updateSettings { $0.cloudServerURL = FakeCloud.server; $0.cloudSyncEnabled = enabled }
        app.store.onNotesRemoved = { [weak sync] in sync?.documentsRemoved($0) }
        app.meetings.store.onDeleted = { [weak sync] in sync?.documentsRemoved([$0]) }
        sync.onDownloaded = { [weak app] in app?.remoteMeetings.refresh() }
        sync.onLibrarySwitched = { [weak app] in app?.remoteMeetings.switchAccount() }
        sync.openURL = { _ in }
        sync.showApp = {}
        if signedIn { try CredentialStore.save(cloud.token, account: "openscribe-cloud:cloud.test", rootURL: root) }
        sync.boot(app: app)
        app.remoteMeetings.refresh()
        return (app, sync)
    }

    @discardableResult
    private func write(_ app: AppController, _ title: String, _ text: String = "text") -> VoiceNote {
        var note = app.store.addManualNote()
        note.title = title
        note.editedText = text
        app.store.updateNote(note)
        return app.store.note(withID: note.id)!
    }

    @discardableResult
    private func addMeeting(_ app: AppController, _ title: String, at date: Date = Date(), minutes: Double = 41, summary: String? = nil) throws -> MeetingRecord {
        var meeting = MeetingRecord(title: title, settings: AppSettings())
        meeting.createdAt = date
        meeting.status = .ready
        meeting.duration = minutes * 60
        meeting.editedSummary = summary
        try app.meetings.store.save(meeting)
        return meeting
    }

    private func signIn(_ sync: CloudSyncController, token: String) async throws {
        var opened: URL?
        sync.openURL = { opened = $0 }
        sync.signIn()
        let items = try XCTUnwrap(URLComponents(url: XCTUnwrap(opened), resolvingAgainstBaseURL: false)?.queryItems)
        let value = { (name: String) in items.first { $0.name == name }?.value }
        cloud.codes[token] = (try XCTUnwrap(value("code_challenge")), token)
        sync.handle(URL(string: "openscribe://auth?code=\(token)&state=\(try XCTUnwrap(value("state")))")!)
        await sync.signInTask?.value
    }

    private func status(_ app: AppController, _ sync: CloudSyncController) -> CloudSyncStatus { ContextAccessView(controller: app, cloud: sync).status }

    // MARK: Upload only

    func testSigningInAgainEndsUploadingOnly() async throws {
        cloud.canRead = false
        let (app, sync) = try start()
        await sync.syncNow()
        XCTAssertNotNil(status(app, sync).signInAgain)
        XCTAssertTrue(status(app, sync).syncDetail().hasPrefix("Uploading only · "))
        sync.signIn()
        sync.cancelSignIn()
        XCTAssertNotNil(status(app, sync).signInAgain, "Giving up changes nothing")
        cloud.canRead = true
        try await signIn(sync, token: "osk_new")
        await sync.syncNow()
        while sync.syncing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(status(app, sync).signInAgain)
        XCTAssertFalse(status(app, sync).syncDetail().contains("Uploading only"))
    }

    func testAnOlderServerHasNoPrompt() async throws {
        cloud.hasDownloads = false
        let (app, sync) = try start()
        let note = write(app, "A")
        await sync.syncNow()
        XCTAssertNil(status(app, sync).signInAgain)
        XCTAssertTrue(status(app, sync).syncDetail().hasPrefix("Uploading only · "))
        XCTAssertEqual(sync.deletedElsewhere([note.id]), 0, "No device can have downloaded it")
    }

    // MARK: Another account

    func testHeldDocumentsAreOfferedToTheRightAccountAndGo() async throws {
        let (app, sync) = try start()
        let note = write(app, "Private")
        try addMeeting(app, "Standup")
        await sync.syncNow()
        XCTAssertNil(status(app, sync).heldNotice)
        FakeCloud.shared = FakeCloud(id: "two", email: "work@example.com", token: "osk_two")
        try await signIn(sync, token: "osk_two")
        XCTAssertEqual(sync.held, .init(notes: 1, meetings: 1))
        app.updateSettings { $0.cloudSyncEnabled = true }
        await sync.syncNow()
        XCTAssertEqual(status(app, sync).heldNotice?.title, "2 notes and meetings are only on this Mac")
        XCTAssertTrue(status(app, sync).heldNotice!.detail.contains("Add them to work@example.com"))
        XCTAssertEqual(sync.deletedElsewhere([note.id]), 0, "This account's devices don't have it")

        // Deleting one here changes the count.
        app.deleteNote(note)
        XCTAssertEqual(status(app, sync).heldNotice?.title, "1 meeting is only on this Mac")
        sync.uploadHeldDocuments()
        XCTAssertNil(status(app, sync).heldNotice)
        await sync.syncNow()
        while sync.syncing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(cloud.live.count, 1)
        XCTAssertNil(status(app, sync).heldNotice)
    }

    func testNothingIsOfferedUntilTheAccountIsKnown() async throws {
        let (app, sync) = try start()
        write(app, "Private")
        await sync.syncNow()
        // Held for the second account, then a third signs in while the server can't say who that is.
        FakeCloud.shared = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        try await signIn(sync, token: "osk_two")
        XCTAssertEqual(sync.heldAccount, "two@example.com")
        FakeCloud.shared = FakeCloud(id: "three", email: "three@example.com", token: "osk_three")
        cloud.failMe = 2
        try await signIn(sync, token: "osk_three")
        XCTAssertNil(status(app, sync).heldNotice)
        sync.uploadHeldDocuments()
        XCTAssertEqual(sync.heldCount, 1, "Not to an account nobody has seen")

        // After a restart it's still nobody's, and never the last account's name.
        let (again, restarted) = try start(enabled: false)
        XCTAssertEqual(restarted.account, .signedIn(email: "your account"))
        XCTAssertNil(restarted.heldAccount)
        restarted.uploadHeldDocuments()
        XCTAssertEqual(restarted.heldCount, 1)
        cloud.failMe = 0
        await restarted.checkAccount()
        XCTAssertEqual(status(again, restarted).heldNotice?.detail.contains("three@example.com"), true)
        XCTAssertFalse(again.settings.cloudSyncEnabled)
        XCTAssertEqual(cloud.uploads, 0)
    }

    // MARK: Too long

    func testRefusedDocumentsAreNamedUntilTheyChange() async throws {
        let (app, sync) = try start()
        let note = write(app, "INVALID"), other = write(app, "Fine")
        await sync.syncNow()
        XCTAssertEqual(sync.refused, [.init(id: note.id, isMeeting: false)])
        XCTAssertEqual(status(app, sync).refusedNotice, .init(title: "1 note is too long to sync", detail: "“INVALID” is still safe on this Mac. Everything else is syncing."))
        let meeting = try addMeeting(app, "INVALID", at: Date().addingTimeInterval(60))
        await sync.syncNow()
        XCTAssertEqual(sync.refused.first, .init(id: meeting.id, isMeeting: true), "Newest first")
        XCTAssertEqual(status(app, sync).refusedNotice?.title, "2 notes and meetings are too long to sync")
        try app.meetings.store.delete(meeting.id)
        app.deleteNote(note)
        XCTAssertNil(status(app, sync).refusedNotice)

        // Refused after an edit, then put back to what the server has.
        var edited = other
        edited.title = "INVALID"
        app.store.updateNote(edited)
        await sync.syncNow()
        XCTAssertEqual(sync.refusedCount, 1)
        app.store.updateNote(other)
        await sync.syncNow()
        XCTAssertEqual(sync.refusedCount, 0)
    }

    // MARK: Other devices' meetings

    func testARemoteMeetingIsListedButNeverARecordAndNeverUploaded() async throws {
        let (app, sync) = try start()
        let id = UUID().uuidString.lowercased()
        cloud.write(id: id, title: "Supplier call", kind: "meeting", extra: ["summary": "Delivery moves.", "transcript": "hello"])
        await sync.syncNow()
        await app.remoteMeetings.loaded()
        XCTAssertEqual(app.remoteMeetings.meetings.map(\.title), ["Supplier call"])
        let host = NSHostingView(rootView: MeetingsView(controller: app, cloud: sync))
        host.frame = NSRect(x: 0, y: 0, width: 980, height: 620)
        host.layoutSubtreeIfNeeded()
        app.meetings.store.flushAll()
        app.meetings.store.rename(UUID(uuidString: id)!, to: "Renamed")
        XCTAssertTrue(app.meetings.store.meetings.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Meetings/\(id.uppercased())").path))
        await sync.syncNow()
        XCTAssertEqual(cloud.uploads, 0)

        // Also not to another account, where it isn't held either: there is nothing here to add.
        FakeCloud.shared = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        try await signIn(sync, token: "osk_two")
        app.updateSettings { $0.cloudSyncEnabled = true }
        XCTAssertEqual(sync.heldCount, 0)
        sync.uploadHeldDocuments()
        await sync.syncNow()
        while sync.syncing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(cloud.uploads, 0)
        XCTAssertEqual(cloud.live, [])
    }

    func testAnArrivingMeetingDoesNotReplaceTheOneOnScreen() async throws {
        let (app, sync) = try start()
        try addMeeting(app, "Standup", at: Date().addingTimeInterval(-3_600))
        app.workspaceSection = .meetings
        let host = NSHostingView(rootView: MeetingsView(controller: app, cloud: sync))
        let window = NSWindow(contentRect: .init(x: -5000, y: -5000, width: 980, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func editor(_ view: NSView) -> MeetingTextArea? { view as? MeetingTextArea ?? view.subviews.lazy.compactMap { editor($0) }.first }
        func settle() async { for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(20)) } }
        await settle()
        let before = try XCTUnwrap(editor(host))
        cloud.write(id: UUID().uuidString, title: "Newer, from the phone", kind: "meeting", extra: ["createdAt": ContextDate.string(Date())])
        await sync.syncNow()
        await app.remoteMeetings.loaded()
        XCTAssertEqual(app.remoteMeetings.meetings.count, 1)
        await settle()
        XCTAssertTrue(editor(host) === before, "Someone may be typing in it")
    }

    func testARemoteMeetingFollowsItsChangesAndDeletion() async throws {
        let (app, sync) = try start()
        let id = UUID().uuidString
        cloud.write(id: id, title: "Before", kind: "meeting")
        await sync.syncNow()
        cloud.write(id: id, title: "After it changed", kind: "meeting")
        await sync.syncNow()
        await app.remoteMeetings.loaded()
        XCTAssertEqual(app.remoteMeetings.meetings.map(\.title), ["After it changed"])
        cloud.write(id: id, deleted: true)
        await sync.syncNow()
        await app.remoteMeetings.loaded()
        XCTAssertTrue(app.remoteMeetings.meetings.isEmpty)
    }

    func testAMeetingDeletedElsewhereIsOnlyOnThisMac() async throws {
        let (app, sync) = try start()
        let kept = try addMeeting(app, "Design catch-up"), other = try addMeeting(app, "Weekly review")
        await sync.syncNow()
        XCTAssertEqual(sync.onlyHere, [])
        cloud.write(id: kept.id.uuidString, deleted: true)
        await sync.syncNow()
        XCTAssertEqual(sync.onlyHere, [kept.id])
        let (_, restarted) = try start()
        XCTAssertEqual(restarted.onlyHere, [kept.id])
        XCTAssertFalse(restarted.onlyHere.contains(other.id))
        try app.meetings.store.delete(kept.id)
        XCTAssertEqual(sync.onlyHere, [])
    }

    // MARK: Deleting

    func testOtherDevicesAreOnlyMentionedWhenTheyLoseTheNote() async throws {
        let (app, sync) = try start()
        let a = write(app, "A"), b = write(app, "B")
        XCTAssertEqual(sync.deletedElsewhere([a.id, b.id]), 0, "Not synced yet")
        await sync.syncNow()
        XCTAssertEqual(sync.deletedElsewhere([a.id, b.id]), 2)
        let new = write(app, "New"), refused = write(app, "INVALID")
        XCTAssertEqual(sync.deletedElsewhere([a.id, b.id, new.id]), 2)
        await sync.syncNow()
        XCTAssertEqual(sync.deletedElsewhere([a.id, b.id, new.id, refused.id]), 3, "The server never took one")
        // What it promises is what happens, also when sync is paused at that moment.
        app.updateSettings { $0.cloudSyncEnabled = false }
        XCTAssertEqual(sync.deletedElsewhere([a.id]), 1)
        app.deleteNote(a)
        await sync.syncNow()
        XCTAssertTrue(cloud.live.contains(a.id.uuidString))
        app.updateSettings { $0.cloudSyncEnabled = true }
        await sync.syncNow()
        XCTAssertFalse(cloud.live.contains(a.id.uuidString))
        await sync.signOut()
        XCTAssertEqual(sync.deletedElsewhere([b.id]), 0)
    }

    func testADayDeletedElsewhereIsOnlyHere() async throws {
        let (app, sync) = try start()
        let day = app.store.addNote(rawText: "one", cleanedText: "one", duration: 1)
        await sync.syncNow()
        XCTAssertEqual(sync.deletedElsewhere([day.id]), 1)
        cloud.write(id: day.id.uuidString, deleted: true)
        await sync.syncNow()
        XCTAssertNotNil(app.store.note(withID: day.id))
        XCTAssertEqual(sync.deletedElsewhere([day.id]), 0)
    }

    // MARK: Pictures

    /// Renders in both appearances, and saves them when OPENSCRIBE_SCREENSHOTS names a folder.
    private func picture<V: View>(_ name: String, width: CGFloat, height: CGFloat? = nil, _ view: V) async throws {
        for (scheme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let host = NSHostingView(rootView: view.frame(width: width).tint(FlowTheme.accent).background(FlowTheme.background).environment(\.colorScheme, scheme == "dark" ? .dark : .light))
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height ?? host.fittingSize.height)
            try await save(host, "\(name)-\(scheme)")
        }
    }

    private func save(_ view: NSView, _ name: String) async throws {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2,
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = view.bounds.size
        // An alert's background belongs to its window.
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5_000, name)
        guard let folder = ProcessInfo.processInfo.environment["OPENSCRIBE_SCREENSHOTS"] else { return }
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    private func settings(_ app: AppController, _ sync: CloudSyncController) -> some View {
        ContextAccessView(controller: app, cloud: sync).cloudSection.padding(16)
    }

    private func today(_ hour: Int, _ minute: Int, daysAgo: Int = 0) -> Date {
        let day = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!
        return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
    }

    func testPictureOfSigningInAgain() async throws {
        cloud.canRead = false
        cloud.email = "you@example.com"
        for index in 0..<128 { cloud.write(id: "\(index)", title: "Note \(index)", body: "text") }
        let (app, sync) = try start()
        await sync.syncNow()
        XCTAssertNotNil(status(app, sync).signInAgain)
        try await picture("1-sign-in-again", width: 740, settings(app, sync))
    }

    func testPictureOfAnotherAccount() async throws {
        let (app, sync) = try start()
        for index in 0..<120 { write(app, "Note \(index)") }
        for index in 0..<8 { try addMeeting(app, "Meeting \(index)") }
        await sync.syncNow()
        FakeCloud.shared = FakeCloud(id: "two", email: "work@example.com", token: "osk_two")
        for index in 0..<12 { cloud.write(id: "\(index)", title: "Work \(index)", body: "text") }
        try await signIn(sync, token: "osk_two")
        app.updateSettings { $0.cloudSyncEnabled = true }
        await sync.syncNow()
        XCTAssertEqual(status(app, sync).heldNotice?.title, "128 notes and meetings are only on this Mac")
        try await picture("2-another-account", width: 740, settings(app, sync))
    }

    func testPictureOfAMeetingThatIsTooLong() async throws {
        cloud.email = "you@example.com"
        cloud.refusedTitles = ["Annual planning, day 1"]
        let (app, sync) = try start()
        try addMeeting(app, "Annual planning, day 1")
        write(app, "Fine")
        await sync.syncNow()
        XCTAssertEqual(status(app, sync).refusedNotice?.title, "1 meeting is too long to sync")
        try await picture("3-too-long", width: 740, settings(app, sync))
    }

    func testPictureOfMeetings() async throws {
        let (app, sync) = try start()
        try addMeeting(app, "Weekly review", at: today(9, 30), minutes: 41, summary: "The new plan starts on Monday.")
        let kept = try addMeeting(app, "Design catch-up", at: today(16, 0, daysAgo: 1), minutes: 18, summary: "The settings page gets fewer rows.")
        await sync.syncNow()
        cloud.write(id: kept.id.uuidString, deleted: true)
        cloud.write(id: UUID().uuidString, title: "Supplier call", kind: "meeting",
                    extra: ["createdAt": ContextDate.string(today(11, 20)), "durationSeconds": 1_440,
                            "summary": "Delivery moves to 14 January. The new price holds for six months.",
                            "actionItems": ["Send the updated order by Friday."],
                            "transcript": "[00:04] Microphone\nCan we still make the December date?\n\n[00:11] System audio\nNot for the full order. 14 January works, and the price stays the same for six months."])
        await sync.syncNow()
        await app.remoteMeetings.loaded()
        try await picture("4-meetings", width: 980, height: 560, MeetingsView(controller: app, cloud: sync))
    }

    /// SwiftUI shows its alerts in an `NSAlert`; this is one with the same texts and buttons.
    func testPictureOfTheDeleteMessages() async throws {
        let (app, sync) = try start()
        for index in 0..<94 { cloud.write(id: UUID().uuidString, title: "Note \(index)", body: "text") }
        await sync.syncNow()
        let ids = app.store.notes.map(\.id)
        let icon = NSImage(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/OpenScribe/Resources/Whisperlight.icns").standardizedFileURL)
        for (name, title, message, button) in [
            ("5-delete-note", "Delete this note?", DeleteMessage.note(isDay: false, synced: sync.deletedElsewhere([ids[0]]) > 0), "Delete"),
            ("5-delete-all", "Delete all notes?", DeleteMessage.allNotes(count: ids.count, synced: sync.deletedElsewhere(ids)), "Delete all")
        ] {
            XCTAssertTrue(message.contains("your other synced devices"))
            for (scheme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = message
                alert.icon = icon
                alert.addButton(withTitle: button).hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                alert.window.appearance = NSAppearance(named: appearance)
                alert.layout()
                try await save(try XCTUnwrap(alert.window.contentView), "\(name)-\(scheme)")
            }
        }
    }
}
