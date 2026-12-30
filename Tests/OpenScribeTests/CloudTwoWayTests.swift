import OpenScribeContext
import SwiftUI
import XCTest
@testable import OpenScribe

/// The whole sync against a stand-in for the Worker, in temporary folders. Never touches the network.
@MainActor
final class CloudTwoWayTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private var apps: [AppController] = []
    private var cloud: FakeCloud { FakeCloud.shared }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-two-way-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "openscribe-two-way-\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        FakeCloud.shared = FakeCloud()
    }

    override func tearDown() async throws {
        apps = []
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    /// The app on this profile. Making a second one is a restart.
    private func start(server: String = FakeCloud.server, signedIn: Bool = true, enabled: Bool = true) throws -> (AppController, CloudSyncController) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeCloudProtocol.self]
        let app = AppController(rootURL: root)
        let sync = CloudSyncController(dataRoot: root, session: URLSession(configuration: configuration), defaults: defaults)
        app.updateSettings { $0.cloudServerURL = server; $0.cloudSyncEnabled = enabled }
        app.store.onNotesRemoved = { [weak sync] in sync?.documentsRemoved($0) }
        app.meetings.store.onDeleted = { [weak sync] in sync?.documentsRemoved([$0]) }
        sync.openURL = { _ in }
        sync.showApp = {}
        if signedIn { try saveToken(cloud.token, server: server) }
        sync.boot(app: app)
        apps.append(app)
        return (app, sync)
    }

    private func saveToken(_ token: String, server: String = FakeCloud.server) throws {
        try CredentialStore.save(token, account: "openscribe-cloud:\(URL(string: server)!.host!)", rootURL: root)
    }

    private func write(_ app: AppController, _ title: String, _ text: String) -> VoiceNote {
        var note = app.store.addManualNote()
        note.createdAt = Date(timeIntervalSince1970: 1_790_000_000)
        note.title = title
        note.editedText = text
        app.store.updateNote(note)
        return app.store.note(withID: note.id)!
    }

    private func edit(_ app: AppController, _ id: UUID, _ text: String) {
        var note = app.store.note(withID: id)!
        note.editedText = text
        app.store.updateNote(note)
    }

    /// Signing in starts a sync of its own.
    private func settle(_ sync: CloudSyncController) async {
        while sync.hasScheduledSync && !sync.syncing { try? await Task.sleep(nanoseconds: 5_000_000) }
        while sync.syncing { try? await Task.sleep(nanoseconds: 5_000_000) }
        await sync.syncNow()
    }

    private func state() throws -> CloudSyncState {
        try JSONDecoder().decode(CloudSyncState.self, from: Data(contentsOf: root.appendingPathComponent(CloudSyncState.fileName)))
    }

    private func addMeeting(_ app: AppController, _ title: String = "Standup") throws -> MeetingRecord {
        var meeting = MeetingRecord(title: title, settings: AppSettings())
        meeting.status = .ready
        meeting.duration = 60
        meeting.userNotes = "my notes"
        try app.meetings.store.save(meeting)
        return meeting
    }

    // MARK: Both directions

    func testNotesTravelBothWaysAndSettle() async throws {
        let (app, sync) = try start()
        let mine = write(app, "Mine", "from the Mac")
        let theirs = UUID().uuidString.lowercased()
        cloud.write(id: theirs, title: "Theirs", body: "from the phone", tags: ["phone"])
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(sync.access, .twoWay)
        let arrived = try XCTUnwrap(app.store.note(withID: UUID(uuidString: theirs)))
        XCTAssertEqual(arrived.displayTitle, "Theirs")
        XCTAssertEqual(arrived.displayText, "from the phone")
        XCTAssertEqual(arrived.tags, ["phone"])
        XCTAssertFalse(arrived.isDailyNote)
        XCTAssertEqual(cloud.documents[mine.id.uuidString]?["body"] as? String, "from the Mac")

        edit(app, arrived.id, "edited on the Mac")
        await sync.syncNow()
        XCTAssertEqual(cloud.documents[theirs]?["body"] as? String, "edited on the Mac")
        XCTAssertEqual(cloud.documents.count, 2)

        cloud.uploads = 0
        await sync.syncNow()
        let (_, restarted) = try start()
        await restarted.syncNow()
        XCTAssertEqual(cloud.uploads, 0, "Nothing changed, also after a restart")
        XCTAssertNil(restarted.error)
    }

    func testApplyingADownloadDoesNotScheduleASync() async throws {
        // Signed in after launch, so the sync at launch isn't waiting as well.
        let (app, sync) = try start(signedIn: false)
        try saveToken(cloud.token)
        await sync.syncNow()
        await settle(sync)
        cloud.write(id: UUID().uuidString, title: "A", body: "a")
        await sync.syncNow()
        XCTAssertEqual(app.store.notes.count, 1)
        XCTAssertFalse(sync.hasScheduledSync)
        _ = write(app, "B", "b")
        XCTAssertTrue(sync.hasScheduledSync, "A real edit does")
    }

    func testConflictKeepsBothTexts() async throws {
        let (app, sync) = try start()
        let note = write(app, "Plan", "base")
        await sync.syncNow()
        cloud.write(id: note.id.uuidString, title: "Plan", body: "phone")
        edit(app, note.id, "mac")
        await sync.syncNow()
        XCTAssertEqual(app.store.note(withID: note.id)?.displayText, "phone")
        let copy = try XCTUnwrap(app.store.notes.first { $0.id != note.id })
        XCTAssertEqual(copy.displayText, "mac")
        XCTAssertTrue(copy.title.hasPrefix("Plan (copy from "))
        XCTAssertEqual(cloud.live, [note.id.uuidString, copy.id.uuidString])
    }

    func testEditDuringSyncIsKeptAndSentNext() async throws {
        let (app, sync) = try start()
        let note = write(app, "Plan", "one")
        cloud.onBatch = { _ in DispatchQueue.main.sync { MainActor.assumeIsolated { self.edit(app, note.id, "two") } }; return nil }
        await sync.syncNow()
        cloud.onBatch = nil
        XCTAssertEqual(app.store.note(withID: note.id)?.displayText, "two")
        await sync.syncNow()
        XCTAssertEqual(cloud.documents[note.id.uuidString]?["body"] as? String, "two")
        XCTAssertEqual(app.store.notes.count, 1)
    }

    func testRaceDuringUploadIsSettledInTheSameSync() async throws {
        let (app, sync) = try start()
        let note = write(app, "Plan", "base")
        await sync.syncNow()
        edit(app, note.id, "mac")
        cloud.onBatch = { cloud in cloud.onBatch = nil; cloud.write(id: note.id.uuidString, title: "Plan", body: "phone"); return nil }
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(Set(app.store.notes.map(\.displayText)), ["phone", "mac"])
        XCTAssertEqual(cloud.live.count, 2)
    }

    // MARK: Deletions

    func testOnlyRealDeletionsReachTheCloud() async throws {
        let (app, sync) = try start()
        let a = write(app, "A", "a"), b = write(app, "B", "b")
        let meeting = try addMeeting(app)
        await sync.syncNow()
        XCTAssertEqual(cloud.live.count, 3)
        app.store.deleteNote(a)
        try app.meetings.store.delete(meeting.id)
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [b.id.uuidString])

        cloud.write(id: b.id.uuidString, deleted: true)
        await sync.syncNow()
        XCTAssertTrue(app.store.notes.isEmpty, "Deleted elsewhere")
    }

    func testDeletionBeforeARestartIsStillSent() async throws {
        let (app, sync) = try start()
        let note = write(app, "A", "a")
        await sync.syncNow()
        app.store.deleteNote(note)
        let (_, restarted) = try start()
        await restarted.syncNow()
        XCTAssertEqual(cloud.live, [])
    }

    func testCorruptNotesFileDeletesNothingAndTheCloudFillsItAgain() async throws {
        let (app, sync) = try start()
        let note = write(app, "A", "precious")
        await sync.syncNow()
        try Data("{ not json".utf8).write(to: root.appendingPathComponent("notes.json"))
        let (restored, restarted) = try start()
        XCTAssertTrue(restored.store.notes.isEmpty)
        await restarted.syncNow()
        XCTAssertEqual(cloud.live, [note.id.uuidString])
        XCTAssertEqual(restored.store.note(withID: note.id)?.displayText, "precious")
    }

    func testMissingFilesDeleteNothing() async throws {
        let (app, sync) = try start()
        _ = write(app, "A", "a")
        let meeting = try addMeeting(app)
        await sync.syncNow()
        try FileManager.default.removeItem(at: root.appendingPathComponent("notes.json"))
        try Data("broken".utf8).write(to: root.appendingPathComponent("Meetings/\(meeting.id.uuidString)/meeting.json"))
        let (_, restarted) = try start()
        await restarted.syncNow()
        XCTAssertEqual(cloud.live.count, 2)
    }

    func testClearingANoteIsAnEditNotADeletion() async throws {
        let (app, sync) = try start()
        var note = write(app, "", "text")
        await sync.syncNow()
        note.editedText = ""
        app.store.updateNote(note)
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [note.id.uuidString])
        XCTAssertEqual(cloud.documents[note.id.uuidString]?["body"] as? String, "")
        XCTAssertEqual(app.store.notes.count, 1)
    }

    // MARK: Meetings

    func testMeetingsFromOtherDevicesAreReadableButNeverRecords() async throws {
        let (app, sync) = try start()
        let id = UUID().uuidString
        cloud.write(id: id, title: "Zurich sync", body: "", kind: "meeting", extra: ["summary": "## Summary\n\nWe chose blue.", "transcript": "[00:01] Ann\nblue it is"])
        cloud.write(id: "future", title: "?", body: "x", kind: "whiteboard")
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertTrue(app.meetings.store.meetings.isEmpty)
        XCTAssertTrue(app.store.notes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Meetings/\(id)").path))
        let library = ContextLibrary.load(root: root)
        XCTAssertEqual(library.documents.map(\.title), ["Zurich sync"])
        let kept = FileManager.default.enumerator(atPath: root.appendingPathComponent("CloudLibrary").path)?.compactMap { $0 as? String }.filter { $0.hasSuffix(".json") }
        XCTAssertEqual(kept?.count, 2, "The unknown kind is kept")
        XCTAssertTrue(ContextLibrary.loadForSync(root: root).documents.isEmpty)
        await sync.syncNow()
        XCTAssertEqual(cloud.uploads, 0)
        cloud.write(id: id, deleted: true)
        await sync.syncNow()
        XCTAssertTrue(ContextLibrary.load(root: root).documents.isEmpty)
    }

    func testAMeetingRecordedHereSurvivesADeletionElsewhereAndStaysOutOfTheCloud() async throws {
        let (app, sync) = try start()
        var meeting = try addMeeting(app)
        await sync.syncNow()
        let id = meeting.id.uuidString
        cloud.write(id: id, title: "Overwritten", body: "elsewhere", kind: "meeting")
        await sync.syncNow()
        XCTAssertEqual(app.meetings.store.record(meeting.id)?.title, "Standup")
        cloud.write(id: id, deleted: true)
        await sync.syncNow()
        meeting.userNotes = "changed later"
        try app.meetings.store.save(meeting)
        await sync.syncNow()
        XCTAssertEqual(app.meetings.store.record(meeting.id)?.userNotes, "changed later")
        XCTAssertEqual(cloud.live, [])
        try app.meetings.store.delete(meeting.id)
        await sync.syncNow()
        XCTAssertNil(sync.error)
    }

    // MARK: Migration

    private func legacy(_ documents: [ContextDocument]) throws {
        struct Old: Encodable {
            struct Entry: Encodable { let hash: String, kind: String, createdAt: Date }
            let server: String, entries: [String: Entry]
        }
        let old = Old(server: FakeCloud.server, entries: Dictionary(uniqueKeysWithValues: documents.map {
            ($0.id, .init(hash: CloudDocuments.fingerprint($0), kind: $0.kind.rawValue, createdAt: $0.createdAt))
        }))
        try JSONEncoder().encode(old).write(to: root.appendingPathComponent("cloud-sync.json"))
        defaults.set(cloud.email, forKey: "cloudAccountEmail:cloud.test")
    }

    func testFirstTwoWayRunAfterTheUpdate() async throws {
        let (seed, _) = try start(signedIn: false)
        let same = write(seed, "Same", "same"), edited = write(seed, "Edited", "before"), gone = write(seed, "Gone", "gone")
        let remote = write(seed, "Remote", "old")
        let meeting = try addMeeting(seed)
        let uploaded = ContextLibrary.loadForSync(root: root).documents
        uploaded.forEach { cloud.write($0) }
        try legacy(uploaded)
        try? FileManager.default.removeItem(at: root.appendingPathComponent(CloudSyncState.fileName))
        // Since the last upload: one edit here, one elsewhere, and one note missing for an unknown reason.
        edit(seed, edited.id, "after")
        cloud.write(id: remote.id.uuidString, title: "Remote", body: "new")
        seed.store.onNotesRemoved = nil
        seed.store.deleteNote(gone)

        let (app, sync) = try start()
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(app.store.notes.count, 4, "No duplicates and no copies")
        XCTAssertEqual(app.store.note(withID: same.id)?.displayText, "same")
        XCTAssertEqual(app.store.note(withID: gone.id)?.displayText, "gone", "Not deleted from the cloud: it comes back")
        XCTAssertEqual(app.store.note(withID: remote.id)?.displayText, "new")
        XCTAssertEqual(cloud.documents[edited.id.uuidString]?["body"] as? String, "after")
        XCTAssertEqual(cloud.live.count, 5)
        XCTAssertEqual(cloud.uploads, 1, "Only the edited note")
        XCTAssertEqual(app.meetings.store.meetings.map(\.id), [meeting.id])
        XCTAssertEqual(sync.heldCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("cloud-sync.json").path), "The old file is left as it was")
    }

    // MARK: Interruptions

    func testInterruptedPagingResumesAfterTheLastSavedPage() async throws {
        let (app, sync) = try start()
        for index in 0..<5 { cloud.write(id: UUID().uuidString, title: "N\(index)", body: "\(index)") }
        cloud.pageSize = 2
        cloud.failDownloadsAfter = 1
        await sync.syncNow()
        XCTAssertNotNil(sync.error)
        XCTAssertEqual(app.store.notes.count, 2)
        XCTAssertEqual(try state().cursor, 2)
        cloud.failDownloadsAfter = nil
        cloud.sinceValues = []
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(cloud.sinceValues.first, 2)
        XCTAssertEqual(app.store.notes.count, 5)
    }

    func testLostUploadReplyIsRecognized() async throws {
        let (app, sync) = try start()
        let note = write(app, "A", "one")
        cloud.loseNextReply = true
        await sync.syncNow()
        XCTAssertNotNil(sync.error)
        XCTAssertEqual(cloud.live.count, 1)
        edit(app, note.id, "two")
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(app.store.notes.count, 1, "Our own write is not a conflict")
        XCTAssertEqual(cloud.documents[note.id.uuidString]?["body"] as? String, "two")

        // The same, then deleted before the next sync.
        edit(app, note.id, "three")
        cloud.loseNextReply = true
        await sync.syncNow()
        app.store.deleteNote(app.store.note(withID: note.id)!)
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [])
        XCTAssertTrue(app.store.notes.isEmpty)
    }

    func testRestartedLibraryKeepsEverythingAndUploadsAgain() async throws {
        let (app, sync) = try start()
        let a = write(app, "A", "a"), b = write(app, "B", "b")
        await sync.syncNow()
        cloud.startOver("second")
        let c = UUID().uuidString
        cloud.write(id: c, title: "C", body: "c")
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(Set(app.store.notes.map(\.id.uuidString)), [a.id.uuidString, b.id.uuidString, c])
        XCTAssertEqual(cloud.live, [a.id.uuidString, b.id.uuidString, c])
    }

    func testLostStateFileCausesNoCopies() async throws {
        let (app, sync) = try start()
        let note = write(app, "A", "a")
        await sync.syncNow()
        try FileManager.default.removeItem(at: root.appendingPathComponent(CloudSyncState.fileName))
        let (again, restarted) = try start()
        await restarted.syncNow()
        XCTAssertEqual(again.store.notes.map(\.id), [note.id])
        XCTAssertEqual(cloud.live, [note.id.uuidString])
    }

    func testRefusedDocumentsDontBlockOthersOrCountAsSynced() async throws {
        let (app, sync) = try start()
        let bad = write(app, "INVALID", "x"), good = write(app, "Good", "y")
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(cloud.live, [good.id.uuidString])
        XCTAssertEqual(sync.refusedCount, 1)
        XCTAssertNotEqual(try state().entries[bad.id.uuidString]?.onServer, true)
        cloud.uploads = 0
        await sync.syncNow()
        XCTAssertEqual(cloud.uploads, 0, "Not sent again unchanged")
        var fixed = bad
        fixed.title = "Fixed"
        app.store.updateNote(fixed)
        await sync.syncNow()
        XCTAssertEqual(cloud.live.count, 2)
        XCTAssertEqual(sync.refusedCount, 0)
    }

    func testABatchThatIsTooLargeIsSplit() async throws {
        let (app, sync) = try start()
        _ = write(app, "A", "a"); _ = write(app, "B", "b")
        let huge = write(app, "Huge", String(repeating: "z", count: 5_000))
        cloud.maxBatchBytes = 3_000
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(cloud.live.count, 2)
        XCTAssertFalse(cloud.live.contains(huge.id.uuidString))
        XCTAssertEqual(sync.refusedCount, 1)
    }

    // MARK: Sessions

    func testOldSessionKeepsUploadingAndAsksToSignInAgain() async throws {
        cloud.canRead = false
        let (app, sync) = try start()
        let note = write(app, "A", "a")
        cloud.write(id: UUID().uuidString, title: "Theirs", body: "b")
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertTrue(sync.needsSignInAgain)
        XCTAssertEqual(cloud.documents[note.id.uuidString]?["body"] as? String, "a")
        XCTAssertFalse(cloud.sawBaseRev)
        XCTAssertEqual(app.store.notes.count, 1)
        app.store.deleteNote(note)
        await sync.syncNow()
        XCTAssertEqual(cloud.live.count, 1, "Deletions still go out")

        // Signing in again on the same account turns on downloads and keeps sync on.
        cloud.canRead = true
        sync.onAccountReplaced = { XCTFail("Same account") }
        try await signIn(sync, code: "code-1", token: "osk_new")
        XCTAssertTrue(app.settings.cloudSyncEnabled)
        await settle(sync)
        XCTAssertEqual(sync.access, .twoWay)
        XCTAssertEqual(app.store.notes.map(\.displayText), ["b"])
        XCTAssertEqual(cloud.revoked, ["osk_test"])
    }

    func testOlderCustomServerStaysUploadOnlyButTheDefaultServerIsAFailure() async throws {
        cloud.hasDownloads = false
        let (app, sync) = try start()
        _ = write(app, "A", "a")
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(sync.access, .uploadOnly(.olderServer))
        XCTAssertEqual(cloud.live.count, 1)

        try FileManager.default.removeItem(at: root.appendingPathComponent(CloudSyncState.fileName))
        let (_, hosted) = try start(server: CloudSyncController.defaultServer)
        cloud.uploads = 0
        await hosted.syncNow()
        XCTAssertNotNil(hosted.error)
        XCTAssertEqual(cloud.uploads, 0)
    }

    func testUnauthorizedDropsTheTokenAndKeepsTheLibrary() async throws {
        let (app, sync) = try start()
        _ = write(app, "A", "a")
        await sync.syncNow()
        cloud.token = "osk_other"
        await sync.syncNow()
        XCTAssertEqual(sync.account, .signedOut)
        XCTAssertNotNil(sync.error)
        XCTAssertEqual(app.store.notes.count, 1)
        XCTAssertNil(CredentialStore.read(account: "openscribe-cloud:cloud.test", rootURL: root))
        XCTAssertFalse(try state().entries.isEmpty, "Signing in again carries on from here")
    }

    func testAnotherAccountNeverGetsThisLibraryByItself() async throws {
        let (app, sync) = try start()
        let old = write(app, "Private", "for account one")
        await sync.syncNow()
        let first = cloud
        FakeCloud.shared = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        let theirs = UUID().uuidString
        cloud.write(id: theirs, title: "Two", body: "from two")
        var replaced = 0
        sync.onAccountReplaced = { replaced += 1 }
        try await signIn(sync, code: "c", token: "osk_two")
        XCTAssertFalse(app.settings.cloudSyncEnabled, "A new account is a new choice")
        XCTAssertEqual(replaced, 1, "Phones must not keep the first account's tokens")
        app.updateSettings { $0.cloudSyncEnabled = true }
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(cloud.live, [theirs])
        XCTAssertEqual(sync.heldCount, 1)
        edit(app, old.id, "edited later")
        let new = write(app, "New", "written after the switch")
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [theirs, new.id.uuidString])
        XCTAssertEqual(first.live, [old.id.uuidString])

        sync.uploadHeldDocuments()
        await sync.syncNow()
        XCTAssertEqual(cloud.live.count, 3, "Only when someone asks")
    }

    func testAfterDeletingCloudDataOnlyTheSameAccountGetsTheLibraryAgain() async throws {
        let (app, sync) = try start()
        _ = write(app, "A", "a")
        await sync.syncNow()
        let deleted = await sync.deleteCloudData()
        XCTAssertTrue(deleted)
        XCTAssertEqual(sync.account, .signedOut)
        XCTAssertEqual(app.store.notes.count, 1)
        cloud.startOver("second")
        try await signIn(sync, code: "same", token: "osk_again")
        app.updateSettings { $0.cloudSyncEnabled = true }
        await sync.syncNow()
        XCTAssertEqual(cloud.live.count, 1)
        _ = await sync.deleteCloudData()

        FakeCloud.shared = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        try await signIn(sync, code: "other", token: "osk_two")
        app.updateSettings { $0.cloudSyncEnabled = true }
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [])
        XCTAssertEqual(sync.heldCount, 1)
    }

    func testRenamedEmailIsTheSameAccount() async throws {
        let (app, sync) = try start()
        _ = write(app, "A", "a")
        await sync.syncNow()
        cloud.email = "renamed@example.com"
        let (again, restarted) = try start()
        await restarted.syncNow()
        XCTAssertEqual(restarted.heldCount, 0)
        XCTAssertTrue(again.settings.cloudSyncEnabled)
    }

    func testAnotherServerWithTheSameTokenHoldsTheLibrary() async throws {
        let (app, sync) = try start()
        _ = write(app, "A", "a")
        await sync.syncNow()
        app.updateSettings { $0.cloudServerURL = FakeCloud.server + "/other" }
        cloud.uploads = 0
        await sync.syncNow()
        XCTAssertFalse(app.settings.cloudSyncEnabled)
        XCTAssertEqual(sync.heldCount, 1)
        XCTAssertEqual(cloud.uploads, 0)
    }

    func testNothingMovesWhileSyncIsOff() async throws {
        let (app, sync) = try start(enabled: false)
        _ = write(app, "A", "a")
        cloud.write(id: UUID().uuidString, title: "B", body: "b")
        await sync.syncNow()
        XCTAssertEqual(cloud.uploads, 0)
        XCTAssertTrue(cloud.sinceValues.isEmpty)
        XCTAssertEqual(app.store.notes.count, 1)
    }

    // MARK: Sign-in

    private func signIn(_ sync: CloudSyncController, code: String, token: String) async throws {
        var opened: URL?
        sync.openURL = { opened = $0 }
        sync.signIn()
        let items = try XCTUnwrap(URLComponents(url: XCTUnwrap(opened), resolvingAgainstBaseURL: false)?.queryItems)
        let value = { (name: String) in items.first { $0.name == name }?.value }
        XCTAssertEqual(value("code_challenge_method"), "S256")
        cloud.codes[code] = (try XCTUnwrap(value("code_challenge")), token)
        sync.handle(URL(string: "openscribe://auth?code=\(code)&state=\(try XCTUnwrap(value("state")))")!)
        await sync.signInTask?.value
    }

    func testChallengeMatchesTheRFCExample() {
        XCTAssertEqual(CloudSyncController.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testCodeSignInAndItsFailures() async throws {
        let (app, sync) = try start(signedIn: false, enabled: false)
        try await signIn(sync, code: "good", token: cloud.token)
        XCTAssertEqual(sync.account, .signedIn(email: cloud.email))
        XCTAssertFalse(app.settings.cloudSyncEnabled, "Uploading stays a separate choice")

        // Giving up on signing in again leaves the session as it was.
        sync.signIn()
        XCTAssertNotNil(sync.linkAccess)
        sync.handle(URL(string: "openscribe://auth?code=x&state=wrong")!)
        XCTAssertNotNil(sync.error)
        sync.cancelSignIn()
        XCTAssertEqual(sync.account, .signedIn(email: cloud.email))

        var opened: URL?
        sync.openURL = { opened = $0 }
        sync.signIn()
        let state = try XCTUnwrap(URLComponents(url: XCTUnwrap(opened), resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
        sync.handle(URL(string: "openscribe://auth?code=used-up&state=\(state)")!)
        await sync.signInTask?.value
        XCTAssertNotNil(sync.error)
        XCTAssertEqual(sync.account, .signedIn(email: cloud.email))
    }

    func testTokensInLinksWorkOnlyForCustomServersAndOnlyUpload() async throws {
        for server in [CloudSyncController.defaultServer, FakeCloud.server] {
            let (app, sync) = try start(server: server, signedIn: false, enabled: false)
            var opened: URL?
            sync.openURL = { opened = $0 }
            sync.signIn()
            let state = try XCTUnwrap(URLComponents(url: XCTUnwrap(opened), resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
            sync.handle(URL(string: "openscribe://auth?token=\(cloud.token)&state=\(state)")!)
            await sync.signInTask?.value
            if server == CloudSyncController.defaultServer {
                XCTAssertEqual(sync.account, .signedOut)
                XCTAssertNotNil(sync.error)
                continue
            }
            XCTAssertEqual(sync.account, .signedIn(email: cloud.email))
            cloud.write(id: UUID().uuidString, title: "B", body: "b")
            _ = write(app, "A", "a")
            app.updateSettings { $0.cloudSyncEnabled = true }
            await sync.syncNow()
            XCTAssertNotEqual(sync.access, .twoWay)
            XCTAssertEqual(app.store.notes.count, 1)
            XCTAssertEqual(cloud.live.count, 2)
        }
    }

    // MARK: Nothing typed is lost

    private func dictate(_ app: AppController, _ text: String) -> VoiceNote {
        app.store.addNote(rawText: text, cleanedText: text, duration: 1)
    }

    private func body(_ id: UUID) -> String? { cloud.documents[id.uuidString]?["body"] as? String }

    private func has(_ app: AppController, _ text: String) -> Bool { app.store.notes.contains { $0.displayText.contains(text) } }

    /// Runs on the main thread while the server handles a request.
    private func onMain(_ work: @escaping @MainActor () -> Void) { DispatchQueue.main.sync { MainActor.assumeIsolated(work) } }

    func testPhoneEditsOfADayNoteAreAllKept() async throws {
        let (app, sync) = try start()
        let day = dictate(app, "first dictation")
        await sync.syncNow()
        cloud.write(id: day.id.uuidString, title: day.title, body: body(day.id)! + "\n\nPHONE-ONE buy milk")
        await sync.syncNow()
        _ = dictate(app, "second dictation")
        await sync.syncNow()
        cloud.write(id: day.id.uuidString, title: day.title, body: body(day.id)! + "\n\nPHONE-TWO call Bob")
        await sync.syncNow()
        await sync.syncNow()
        for text in ["PHONE-ONE", "PHONE-TWO"] {
            XCTAssertTrue(has(app, text), text)
            XCTAssertTrue(cloud.documents.values.contains { ($0["body"] as! String).contains(text) }, text)
        }
        // Without an upload in between, the phone goes on from its own text: no copy per keystroke.
        let count = app.store.notes.count
        cloud.write(id: day.id.uuidString, title: day.title, body: body(day.id)! + " at five")
        await sync.syncNow()
        XCTAssertEqual(app.store.notes.count, count)
        XCTAssertTrue(has(app, "call Bob at five"))
    }

    func testAnEditOfTheCopyItselfIsNotOverwritten() async throws {
        let (app, sync) = try start()
        let day = dictate(app, "dictation")
        await sync.syncNow()
        cloud.write(id: day.id.uuidString, title: day.title, body: "PHONE-ONE")
        await sync.syncNow()
        let copy = try XCTUnwrap(app.store.notes.first { !$0.isDailyNote })
        // The phone edits the copy, then the day again, before this Mac looks.
        cloud.write(id: copy.id.uuidString, title: copy.title, body: "EDITED COPY")
        cloud.write(id: day.id.uuidString, title: day.title, body: "PHONE-TWO")
        await sync.syncNow()
        await sync.syncNow()
        XCTAssertTrue(has(app, "EDITED COPY"))
        XCTAssertTrue(has(app, "PHONE-TWO"))
    }

    func testNoteDeletedDuringFirstUploadStaysDeleted() async throws {
        let (app, sync) = try start()
        for index in 0..<160 { _ = write(app, "N\(index)", "text \(index)") }
        let last = try XCTUnwrap(ContextLibrary.loadForSync(root: root).documents.last?.id)
        let victim = try XCTUnwrap(app.store.note(withID: UUID(uuidString: last)))
        cloud.onBatch = { cloud in cloud.onBatch = nil; self.onMain { app.store.deleteNote(victim) }; return nil }
        await sync.syncNow()
        await sync.syncNow()
        XCTAssertNil(app.store.note(withID: victim.id))
        XCTAssertNil(cloud.documents[victim.id.uuidString], "Never sent")
        XCTAssertEqual(cloud.live.count, 159)
    }

    func testNoteDeletedWhileABatchIsSplitIsNeverSent() async throws {
        let (app, sync) = try start()
        for index in 0..<4 { _ = write(app, "N\(index)", "text \(index)") }
        let last = try XCTUnwrap(ContextLibrary.loadForSync(root: root).documents.last?.id)
        let victim = try XCTUnwrap(app.store.note(withID: UUID(uuidString: last)))
        cloud.onBatch = { cloud in cloud.onBatch = nil; self.onMain { app.store.deleteNote(victim) }; return 413 }
        await sync.syncNow()
        XCTAssertNil(cloud.documents[victim.id.uuidString])
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertNil(app.store.note(withID: victim.id))
        XCTAssertEqual(cloud.live.count, 3)
    }

    func testOldCopyInARestartedLibraryDoesNotReplaceANewerNote() async throws {
        let (app, sync) = try start()
        let note = write(app, "Plan", "version one"), same = write(app, "Same", "same")
        await sync.syncNow()
        edit(app, note.id, "version two, much longer")
        await sync.syncNow()
        cloud.startOver("second")
        cloud.write(id: note.id.uuidString, title: "Plan", body: "version one")
        cloud.write(id: same.id.uuidString, title: "Same", body: "same")
        await sync.syncNow()
        XCTAssertTrue(has(app, "version two, much longer"))
        XCTAssertTrue(has(app, "version one"))
        XCTAssertEqual(app.store.notes.count, 3, "Identical text makes no copy")
        XCTAssertEqual(cloud.live.count, 3)
        XCTAssertTrue(try state().entries.values.allSatisfy(\.onServer))
        cloud.uploads = 0
        await sync.syncNow()
        XCTAssertEqual(cloud.uploads, 0)
    }

    func testARestartedLibraryStillLeavesOutWhatWasDeletedElsewhere() async throws {
        let (app, sync) = try start()
        let day = dictate(app, "one")
        let meeting = try addMeeting(app)
        await sync.syncNow()
        cloud.write(id: day.id.uuidString, deleted: true)
        cloud.write(id: meeting.id.uuidString, deleted: true)
        await sync.syncNow()
        cloud.startOver("second")
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [])
        XCTAssertFalse(try state().entries.values.contains(where: \.onServer))
        _ = dictate(app, "two")
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [day.id.uuidString])
    }

    func testRevisionsFromAnUploadOnlySessionDontOutliveTheLibrary() async throws {
        cloud.rev = 900
        cloud.canRead = false
        let (app, sync) = try start()
        let a = write(app, "A", "a"), b = write(app, "B", "b")
        await sync.syncNow()
        cloud.startOver("second")
        cloud.canRead = true
        cloud.write(id: a.id.uuidString, title: "A", body: "a edited on the phone")
        await sync.syncNow()
        await sync.syncNow()
        XCTAssertEqual(app.store.note(withID: a.id)?.displayText, "a edited on the phone")
        XCTAssertTrue(cloud.live.contains(b.id.uuidString))
    }

    func testAnUploadOnlySessionThatCarriesOnMakesNoCopies() async throws {
        cloud.canRead = false
        let (app, sync) = try start()
        let a = write(app, "A", "a"), day = dictate(app, "one")
        let meeting = try addMeeting(app)
        await sync.syncNow()
        cloud.canRead = true
        cloud.uploads = 0
        await sync.syncNow()
        XCTAssertEqual(sync.access, .twoWay)
        XCTAssertEqual(cloud.uploads, 0)
        XCTAssertEqual(Set(app.store.notes.map(\.id)), [a.id, day.id])
        XCTAssertEqual(cloud.live, [a.id.uuidString, day.id.uuidString, meeting.id.uuidString])
    }

    // MARK: Lost replies

    func testUndoingAnEditWhoseReplyWasLostReachesTheCloud() async throws {
        let (app, sync) = try start()
        let note = write(app, "A", "one")
        await sync.syncNow()
        edit(app, note.id, "two")
        cloud.loseNextReply = true
        await sync.syncNow()
        XCTAssertEqual(body(note.id), "two")
        edit(app, note.id, "one")
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(app.store.notes.map(\.displayText), ["one"])
        XCTAssertEqual(body(note.id), "one")
        cloud.uploads = 0
        await sync.syncNow()
        XCTAssertEqual(cloud.uploads, 0)
    }

    func testUndoingALostEditInAnUploadOnlySession() async throws {
        cloud.canRead = false
        let (app, sync) = try start()
        let note = write(app, "A", "one")
        await sync.syncNow()
        edit(app, note.id, "two")
        cloud.loseNextReply = true
        await sync.syncNow()
        edit(app, note.id, "one")
        await sync.syncNow()
        XCTAssertEqual(body(note.id), "one")
    }

    func testUndoingALostEditThatAnotherDeviceChangedOrDeletedKeepsTheText() async throws {
        let (app, sync) = try start()
        let changed = write(app, "A", "one"), deleted = write(app, "B", "uno")
        await sync.syncNow()
        edit(app, changed.id, "two")
        edit(app, deleted.id, "dos")
        cloud.loseNextReply = true
        await sync.syncNow()
        cloud.write(id: changed.id.uuidString, title: "A", body: "two, and the phone")
        cloud.write(id: deleted.id.uuidString, deleted: true)
        edit(app, changed.id, "one")
        edit(app, deleted.id, "uno")
        await sync.syncNow()
        XCTAssertEqual(Set(app.store.notes.map(\.displayText)), ["one", "two, and the phone", "uno"])
        XCTAssertEqual(cloud.live.count, 3)
    }

    func testANoteRestoredAfterALostDeletionStays() async throws {
        let (app, sync) = try start()
        let note = write(app, "A", "one")
        await sync.syncNow()
        app.store.deleteNote(note)
        cloud.loseNextReply = true
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [])
        app.store.updateNote(note)
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(app.store.notes.map(\.id), [note.id])
        XCTAssertEqual(cloud.live, [note.id.uuidString])
        XCTAssertEqual(body(note.id), "one")
    }

    func testUndoingALostDayNoteUploadReachesTheCloudButAPhoneEditIsNotOverwritten() async throws {
        let (app, sync) = try start()
        let day = dictate(app, "one")
        await sync.syncNow()
        let before = body(day.id)
        _ = dictate(app, "two")
        cloud.loseNextReply = true
        await sync.syncNow()
        XCTAssertNotEqual(body(day.id), before)
        app.store.removeCapture(try XCTUnwrap(app.store.note(withID: day.id)?.captures?.last?.id), from: day.id)
        await sync.syncNow()
        XCTAssertEqual(body(day.id), before)

        cloud.write(id: day.id.uuidString, title: day.title, body: "from the phone")
        await sync.syncNow()
        cloud.write(id: day.id.uuidString, title: day.title, body: "from the phone") // Saved again unchanged.
        await sync.syncNow()
        cloud.write(id: day.id.uuidString, title: "Renamed", body: "from the phone")
        await sync.syncNow()
        await sync.syncNow()
        XCTAssertEqual(body(day.id), "from the phone", "Nothing changed here, so the day isn't pushed back")
        XCTAssertEqual(app.store.notes.count, 2)
        XCTAssertEqual(app.store.note(withID: day.id)?.displayTitle, "Renamed")
    }

    func testARecordingIsPushedAgainOnlyAfterItsOwnLostUpload() async throws {
        let (app, sync) = try start()
        var meeting = try addMeeting(app)
        await sync.syncNow()
        let id = meeting.id.uuidString
        cloud.write(id: id, title: "Elsewhere", body: "elsewhere", kind: "meeting")
        await sync.syncNow()
        await sync.syncNow()
        XCTAssertEqual(cloud.documents[id]?["title"] as? String, "Elsewhere")

        meeting.title = "Two"
        try app.meetings.store.save(meeting)
        cloud.loseNextReply = true
        await sync.syncNow()
        XCTAssertEqual(cloud.documents[id]?["title"] as? String, "Two")
        meeting.title = "Standup"
        try app.meetings.store.save(meeting)
        await sync.syncNow()
        XCTAssertEqual(cloud.documents[id]?["title"] as? String, "Standup")
    }

    // MARK: Day note titles

    func testRenamingADayNoteElsewhereWhileDictatingHere() async throws {
        let (app, sync) = try start()
        let day = dictate(app, "one")
        await sync.syncNow()
        cloud.write(id: day.id.uuidString, title: "Renamed", body: body(day.id)!, tags: ["trip"], extra: ["durationSeconds": 1])
        _ = dictate(app, "two")
        await sync.syncNow()
        XCTAssertEqual(app.store.notes.count, 1)
        XCTAssertEqual(app.store.note(withID: day.id)?.displayTitle, "Renamed")
        XCTAssertEqual(cloud.documents[day.id.uuidString]?["title"] as? String, "Renamed")
        XCTAssertEqual(cloud.documents[day.id.uuidString]?["tags"] as? [String], ["trip"])
        XCTAssertTrue(body(day.id)!.contains("two"))
    }

    // MARK: Open editors

    private func textView(_ view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
        return view.subviews.lazy.compactMap { self.textView($0) }.first
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private func show<V: View>(_ view: V) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: -5000, y: -5000, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func type(_ text: String, in host: NSView) throws {
        let view = try XCTUnwrap(textView(host))
        view.insertText(text, replacementRange: NSRange(location: (view.string as NSString).length, length: 0))
    }

    /// ⌘N in the notes page, with "hello" typed, saved and synced.
    private func newNote(_ app: AppController, _ sync: CloudSyncController) async throws -> (NSWindow, NSView, UUID) {
        app.workspaceSection = .notes
        let (window, host) = show(NotesView(controller: app))
        await pause(0.3)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45))
        XCTAssertTrue(window.performKeyEquivalent(with: key))
        await pause(0.5)
        try type("hello", in: host)
        await pause(0.7)
        let id = try XCTUnwrap(app.store.notes.first?.id)
        await sync.syncNow()
        XCTAssertEqual(cloud.live, [id.uuidString])
        return (window, host, id)
    }

    func testTypingInAnOpenEditorSurvivesADownload() async throws {
        let (app, sync) = try start()
        let note = write(app, "Plan", "base")
        await sync.syncNow()
        let (window, host) = show(NoteEditorView(note: note, controller: app, onDelete: {}))
        defer { window.contentView = nil }
        await pause(0.3)
        cloud.write(id: note.id.uuidString, title: "Plan", body: "phone")
        try type(" MACTYPED", in: host)
        await sync.syncNow()
        await pause(0.8)
        XCTAssertTrue(has(app, "MACTYPED"))
        XCTAssertTrue(app.store.notes.contains { $0.displayText == "phone" })
    }

    func testTypingInANewNoteDeletedElsewhere() async throws {
        let (app, sync) = try start()
        let (window, host, id) = try await newNote(app, sync)
        defer { window.contentView = nil }
        cloud.write(id: id.uuidString, deleted: true)
        await sync.syncNow()
        await pause(0.4)
        guard textView(host) != nil else { return } // A closed editor takes no typing.
        try type(" AND MORE", in: host)
        await pause(0.8)
        XCTAssertTrue(has(app, "AND MORE"))
    }

    func testTypingGoesOnInANoteThatMovedToANewId() async throws {
        let (app, sync) = try start()
        let (window, host, id) = try await newNote(app, sync)
        defer { window.contentView = nil }
        cloud.write(id: id.uuidString, deleted: true)
        try type(" UNSAVED", in: host)
        await sync.syncNow()
        XCTAssertNil(app.store.note(withID: id))
        XCTAssertTrue(has(app, "hello UNSAVED"))
        await pause(0.4)
        try type(" AND MORE", in: host)
        await pause(0.8)
        XCTAssertEqual(app.store.notes.map(\.displayText), ["hello UNSAVED AND MORE"])
        await sync.syncNow()
        XCTAssertEqual(cloud.live.count, 1)
    }

    func testTypingInAnEditorThatOutlivesItsNoteIsSavedAsANewNote() async throws {
        let (app, sync) = try start()
        let note = write(app, "Plan", "base"), other = write(app, "Other", "deleted here")
        await sync.syncNow()
        // On their own, these stay open whatever happens to the note.
        let (window, host) = show(NoteEditorView(note: note, controller: app, onDelete: {}))
        let (second, otherHost) = show(NoteEditorView(note: other, controller: app, onDelete: {}))
        defer { window.contentView = nil; second.contentView = nil }
        await pause(0.3)
        cloud.write(id: note.id.uuidString, deleted: true)
        await sync.syncNow()
        app.deleteNote(other)
        try type(" TYPED", in: host)
        try type(" GONE", in: otherHost)
        await pause(0.8)
        XCTAssertEqual(app.store.notes.map(\.displayText), ["base TYPED"], "Only what another device deleted comes back")
        XCTAssertNotEqual(app.store.notes.first?.id, note.id)
        try type(" MORE", in: host)
        await pause(0.8)
        XCTAssertEqual(app.store.notes.map(\.displayText), ["base TYPED MORE"])
    }

    // MARK: Sessions that change halfway

    func testSigningInAgainKeepsSyncOnWhenTheAccountCantBeCheckedYet() async throws {
        let (app, sync) = try start()
        _ = write(app, "A", "a")
        await sync.syncNow()
        app.updateSettings { $0.cloudSyncScreenshots = true }
        cloud.failMe = 1
        try await signIn(sync, code: "same", token: "osk_new")
        XCTAssertTrue(app.settings.cloudSyncEnabled)
        XCTAssertTrue(app.settings.cloudSyncScreenshots)
        await settle(sync)
        XCTAssertNil(sync.error)
        XCTAssertTrue(app.settings.cloudSyncEnabled)
        XCTAssertEqual(sync.account, .signedIn(email: cloud.email))
    }

    func testAnotherAccountThatCantBeCheckedYetGetsNothing() async throws {
        // Signed in to the first account without anything synced, and synced.
        for synced in [false, true] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(CloudSyncState.fileName))
            FakeCloud.shared = FakeCloud()
            let (app, sync) = try start(signedIn: false, enabled: false)
            try await signIn(sync, code: "one", token: cloud.token)
            app.updateSettings { $0.cloudSyncEnabled = true }
            if app.store.notes.isEmpty { _ = write(app, "Private", "for account one") }
            if synced { await sync.syncNow() }
            FakeCloud.shared = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
            cloud.failMe = 1
            try await signIn(sync, code: "two", token: "osk_two")
            await settle(sync)
            XCTAssertFalse(app.settings.cloudSyncEnabled)
            XCTAssertEqual(cloud.uploads, 0)
            await sync.signOut()
        }
    }

    func testAFileUploadedAsTheSessionEndsIsNotRecorded() async throws {
        let (app, sync) = try start()
        app.updateSettings { $0.cloudSyncScreenshots = true; $0.cloudMediaReviewPending = false }
        try addScreenshot(app)
        cloud.onFile = { cloud in cloud.onFile = nil; self.onMain { try? self.saveToken("osk_other") } }
        await sync.syncNow()
        XCTAssertEqual(cloud.files.count, 1)
        XCTAssertEqual(try state().media ?? [:], [:])
    }

    // MARK: Files

    @discardableResult
    private func addScreenshot(_ app: AppController) throws -> NoteCapture {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try FileManager.default.createDirectory(at: app.store.attachmentsURL, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: app.store.attachmentURL("one.png"))
        let shot = NoteCapture(id: UUID(), createdAt: Date(), title: "", rawText: "", text: "", duration: 0, sourceApplication: nil,
                               sourceBundleIdentifier: nil, kind: .screenshot, attachment: "one.png", meetingID: nil)
        app.store.addCapture(shot)
        return shot
    }

    func testScreenshotsStillUploadForANoteWhoseRevisionChanged() async throws {
        let (app, sync) = try start()
        app.updateSettings { $0.cloudSyncScreenshots = true; $0.cloudMediaReviewPending = false }
        let name = "shot.png"
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try FileManager.default.createDirectory(at: app.store.attachmentsURL, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: app.store.attachmentURL(name))
        app.store.addNote(rawText: "hello", cleanedText: "Hello.", duration: 1)
        await sync.syncNow()
        let day = try XCTUnwrap(app.store.notes.first)
        cloud.write(id: day.id.uuidString, title: "Renamed day", body: try XCTUnwrap(cloud.documents[day.id.uuidString]?["body"] as? String))
        let shot = NoteCapture(id: UUID(), createdAt: Date(), title: "", rawText: "", text: "", duration: 0, sourceApplication: nil,
                               sourceBundleIdentifier: nil, kind: .screenshot, attachment: name, meetingID: nil)
        app.store.addCapture(shot)
        await sync.syncNow()
        await sync.syncNow()
        XCTAssertNil(sync.error)
        XCTAssertEqual(cloud.files, ["\(day.id.uuidString)/\(shot.id.uuidString)"])
        // The file going missing removes nothing; removing the entry does.
        try FileManager.default.removeItem(at: app.store.attachmentURL(name))
        await sync.syncNow()
        XCTAssertEqual(cloud.files.count, 1)
        app.store.removeCapture(shot.id, from: day.id)
        await sync.syncNow()
        XCTAssertEqual(cloud.files, [])
    }
}

/// The Worker as docs/SYNC.md describes it, for one account.
final class FakeCloud: @unchecked Sendable {
    nonisolated(unsafe) static var shared = FakeCloud()
    static let server = "https://cloud.test"

    let id: String
    var email: String
    var token: String
    var documents: [String: [String: Any]] = [:]
    var rev = 0
    var library = "first"
    var pageSize = 100
    var canRead = true
    var hasDownloads = true
    var maxBatchBytes = 5_000_000
    var failDownloadsAfter: Int?
    var loseNextReply = false
    var refusedTitles: Set<String> = ["INVALID"]
    /// Runs before a batch is handled; a status refuses it.
    var onBatch: ((FakeCloud) -> Int?)?
    /// Runs before an attachment is stored.
    var onFile: ((FakeCloud) -> Void)?
    /// How many times `/me` fails.
    var failMe = 0
    /// Like a server from before accounts had ids.
    var hidesID = false
    var codes: [String: (challenge: String, token: String)] = [:]
    var uploads = 0
    var sawBaseRev = false
    var sinceValues: [Int] = []
    var revoked: [String] = []
    var files: Set<String> = []

    init(id: String = "one", email: String = "one@example.com", token: String = "osk_test") {
        self.id = id
        self.email = email
        self.token = token
    }

    var live: Set<String> { Set(documents.filter { $0.value["deleted"] as? Bool != true }.keys) }

    func write(id: String, title: String = "", body: String = "", kind: String = "note", tags: [String] = [], deleted: Bool = false, extra: [String: Any] = [:]) {
        rev += 1
        var document: [String: Any] = ["id": id, "kind": kind, "title": title, "body": body, "tags": tags, "deleted": deleted, "rev": rev,
                                       "createdAt": "2026-11-16T15:09:43.123Z", "updatedAt": "2026-11-16T15:09:43.123Z", "durationSeconds": 0]
        document.merge(extra) { $1 }
        documents[id] = document
    }

    func write(_ document: ContextDocument) {
        rev += 1
        var json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as! [String: Any]
        json["rev"] = rev
        documents[document.id] = json
    }

    func startOver(_ name: String) { documents = [:]; rev = 0; library = name }

    enum Reply { case json(Int, [String: Any]), lost }

    func handle(_ request: URLRequest, body: Data) -> Reply {
        let path = request.url!.path.replacingOccurrences(of: "/other", with: "")
        let sent = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        if path == "/app/token" {
            guard let code = sent["code"] as? String, let grant = codes.removeValue(forKey: code),
                  let verifier = sent["verifier"] as? String, CloudSyncController.challenge(for: verifier) == grant.challenge else {
                return .json(400, ["error": "invalid_grant"])
            }
            if grant.token != token { token = grant.token }
            return .json(200, ["token": grant.token])
        }
        let bearer = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        if path == "/api/v1/logout" { revoked.append(bearer ?? ""); return .json(200, ["revoked": true]) }
        if bearer == token, path == "/api/v1/account" { documents = [:]; return .json(200, ["deleted": true]) }
        guard bearer == token else { return .json(401, ["error": "unauthorized"]) }
        switch (request.httpMethod ?? "GET", path) {
        case ("GET", "/api/v1/me"):
            if failMe > 0 { failMe -= 1; return .json(503, ["error": "busy"]) }
            var me: [String: Any] = ["email": email, "documentCount": live.count]
            if !hidesID { me["id"] = id }
            return .json(200, me)
        case ("GET", "/api/v1/documents"):
            guard hasDownloads else { return .json(404, ["error": "not_found"]) }
            guard canRead else { return .json(403, ["error": "sign_in_again"]) }
            let since = Int(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "since" }!.value!)!
            sinceValues.append(since)
            if let limit = failDownloadsAfter, sinceValues.count > limit { return .json(503, ["error": "busy"]) }
            let newer = documents.values.filter { ($0["rev"] as! Int) > since }.sorted { ($0["rev"] as! Int) < ($1["rev"] as! Int) }
            let page = Array(newer.prefix(pageSize))
            return .json(200, ["library": library, "documents": page, "cursor": page.last?["rev"] as? Int ?? since, "hasMore": newer.count > page.count])
        case ("POST", "/api/v1/documents/batch"):
            if let status = onBatch?(self) { return .json(status, ["error": "refused"]) }
            if body.count > maxBatchBytes { return .json(413, ["error": "payload_too_large"]) }
            var results: [[String: Any]] = [], errors: [[String: Any]] = []
            for (index, document) in (sent["documents"] as! [[String: Any]]).enumerated() {
                uploads += 1
                let id = document["id"] as! String
                let current = documents[id]?["rev"] as? Int ?? 0
                let base = document["baseRev"] as? Int
                if base != nil { sawBaseRev = true }
                if refusedTitles.contains(document["title"] as? String ?? "") {
                    results.append(["index": index, "id": id, "status": "invalid"])
                    errors.append(["index": index, "id": id, "error": "invalid"])
                } else if let base, base != current {
                    results.append(["index": index, "id": id, "status": "conflict", "rev": current])
                } else {
                    rev += 1
                    var stored = document
                    stored["baseRev"] = nil
                    stored["rev"] = rev
                    documents[id] = stored
                    if document["deleted"] as? Bool == true { files = files.filter { !$0.hasPrefix(id + "/") } }
                    results.append(["index": index, "id": id, "status": "accepted", "rev": rev])
                }
            }
            if loseNextReply { loseNextReply = false; return .lost }
            // An older server doesn't report revisions.
            return .json(200, hasDownloads ? ["results": results, "errors": errors] : ["errors": errors])
        default:
            guard path.hasPrefix("/api/v1/attachments/") else { return .json(404, ["error": "not_found"]) }
            let key = String(path.dropFirst("/api/v1/attachments/".count))
            guard live.contains(String(key.split(separator: "/")[0])) else { return .json(404, ["error": "document_not_found"]) }
            onFile?(self)
            if request.httpMethod == "DELETE" { files.remove(key) } else { files.insert(key) }
            return .json(200, [:])
        }
    }
}

final class FakeCloudProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
            stream.close()
        }
        switch FakeCloud.shared.handle(request, body: body) {
        case .lost:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case let .json(status, json):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
