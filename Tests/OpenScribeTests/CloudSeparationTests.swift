import OpenScribeContext
import XCTest
@testable import OpenScribe

/// Downloads of several accounts on one Mac: only the current account's are shown, searched and served by the local MCP server.
@MainActor
final class CloudSeparationTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private var apps: [AppController] = []
    private var cloud: FakeCloud { FakeCloud.shared }
    private var library: URL { root.appendingPathComponent("CloudLibrary") }
    private var stateFile: URL { root.appendingPathComponent("cloud-library.json") }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-separation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "openscribe-separation-\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        FakeCloud.shared = FakeCloud()
    }

    override func tearDown() async throws {
        apps = []
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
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
        apps.append(app)
        return (app, sync)
    }

    private func signIn(_ app: AppController, _ sync: CloudSyncController, _ server: FakeCloud) async throws {
        FakeCloud.shared = server
        server.token = "osk_" + UUID().uuidString
        var opened: URL?
        sync.openURL = { opened = $0 }
        sync.signIn()
        let items = try XCTUnwrap(URLComponents(url: XCTUnwrap(opened), resolvingAgainstBaseURL: false)?.queryItems)
        let value = { (name: String) in items.first { $0.name == name }?.value }
        server.codes["code"] = (try XCTUnwrap(value("code_challenge")), server.token)
        sync.handle(URL(string: "openscribe://auth?code=code&state=\(try XCTUnwrap(value("state")))")!)
        await sync.signInTask?.value
        app.updateSettings { $0.cloudSyncEnabled = true }
        await settle(sync)
    }

    private func settle(_ sync: CloudSyncController) async {
        while sync.syncing { try? await Task.sleep(for: .milliseconds(5)) }
        await sync.syncNow()
        while sync.syncing { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// What the page lists and what the local MCP server answers with, which must agree.
    private func visible(_ app: AppController, file: StaticString = #filePath, line: UInt = #line) async -> [String] {
        app.remoteMeetings.refresh()
        await app.remoteMeetings.loaded()
        let shown = app.remoteMeetings.meetings.map(\.title).sorted()
        XCTAssertEqual(served(), shown, "The MCP server and the page", file: file, line: line)
        return shown
    }

    private func served() -> [String] {
        let local = Set(ContextLibrary.loadForSync(root: root).documents.map(\.id))
        return ContextLibrary.load(root: root).documents.filter { !local.contains($0.id) }.map(\.title).sorted()
    }

    private func meeting(_ server: FakeCloud, _ title: String, id: String = UUID().uuidString) {
        server.write(id: id, title: title, kind: "meeting", extra: ["summary": "About \(title)", "transcript": "secret"])
    }

    /// Every document on disk, wherever it is.
    private func onDisk() -> Int {
        FileManager.default.enumerator(atPath: library.path)?.compactMap { $0 as? String }.filter { $0.hasSuffix(".json") }.count ?? 0
    }

    /// As the version before accounts had folders leaves them.
    private func flatten() throws {
        for path in FileManager.default.enumerator(atPath: library.path)?.compactMap({ $0 as? String }).filter({ $0.contains("/") }) ?? [] {
            try FileManager.default.moveItem(at: library.appendingPathComponent(path), to: library.appendingPathComponent((path as NSString).lastPathComponent))
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: library.path) where !name.hasSuffix(".json") {
            try FileManager.default.removeItem(at: library.appendingPathComponent(name))
        }
        try editState { $0["downloads"] = nil }
    }

    private func editState(_ change: (inout [String: Any]) -> Void) throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as? [String: Any])
        change(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: stateFile, options: .atomic)
    }

    // MARK: Accounts

    func testAnotherAccountNeverSeesTheFirstOnesMeetings() async throws {
        let one = cloud, two = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        meeting(one, "One's", id: "shared-id")
        one.write(id: "future", title: "?", kind: "whiteboard")
        meeting(two, "Two's", id: "shared-id")
        let (app, sync) = try start()
        await sync.syncNow()
        var shown = await visible(app)
        XCTAssertEqual(shown, ["One's"])

        try await signIn(app, sync, two)
        shown = await visible(app)
        XCTAssertEqual(shown, ["Two's"])
        XCTAssertNil(ContextLibrary.load(root: root).documents.first { $0.title == "One's" })
        XCTAssertEqual(onDisk(), 3, "Nothing is deleted by switching")
        two.write(id: "shared-id", deleted: true)
        await settle(sync)
        shown = await visible(app)
        XCTAssertEqual(shown, [])

        // The first account comes back, offline apart from saying who it is: its downloads are there at once.
        one.failDownloadsAfter = 0
        try await signIn(app, sync, one)
        shown = await visible(app)
        XCTAssertEqual(shown, ["One's"])
        XCTAssertEqual(onDisk(), 2)
        XCTAssertEqual(two.uploads + one.uploads, 0)
    }

    func testTheLastAccountsMeetingsGoTheMomentAnotherOneIsKnown() async throws {
        meeting(cloud, "One's")
        let (app, sync) = try start()
        await sync.syncNow()
        await app.remoteMeetings.loaded()
        XCTAssertEqual(app.remoteMeetings.meetings.count, 1)
        app.remoteMeetings.refresh() // Reading the first account's while the second signs in.
        let two = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        two.failDownloadsAfter = 0
        try await signIn(app, sync, two)
        XCTAssertEqual(app.remoteMeetings.meetings.count, 0)
        await app.remoteMeetings.loaded()
        XCTAssertEqual(app.remoteMeetings.meetings.count, 0)
        XCTAssertEqual(served(), [])
    }

    func testSigningOutAndDeletingCloudDataKeepTheLastAccountsMeetings() async throws {
        let one = cloud
        meeting(one, "One's")
        let (app, sync) = try start()
        await sync.syncNow()
        await sync.signOut()
        var shown = await visible(app)
        XCTAssertEqual(shown, ["One's"])
        let (again, restarted) = try start(signedIn: false)
        shown = await visible(again)
        XCTAssertEqual(shown, ["One's"], "Also after a restart")

        try await signIn(again, restarted, one)
        let deleted = await restarted.deleteCloudData()
        XCTAssertTrue(deleted)
        shown = await visible(again)
        XCTAssertEqual(shown, ["One's"])
        try await signIn(again, restarted, FakeCloud(id: "two", email: "two@example.com", token: "osk_two"))
        shown = await visible(again)
        XCTAssertEqual(shown, [])
        one.startOver("second")
        try await signIn(again, restarted, one)
        shown = await visible(again)
        XCTAssertEqual(shown, ["One's"])
    }

    func testTheSameAccountUnderAnotherAddress() async throws {
        meeting(cloud, "Mine")
        let (app, sync) = try start()
        await sync.syncNow()
        cloud.email = "renamed@example.com"
        try await signIn(app, sync, cloud)
        let shown = await visible(app)
        XCTAssertEqual(shown, ["Mine"])
        XCTAssertEqual(onDisk(), 1)
    }

    func testAServerThatStartsAndStopsSendingIds() async throws {
        let one = cloud, two = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        one.hidesID = true
        meeting(one, "One's")
        let (app, sync) = try start()
        await sync.syncNow()
        var shown = await visible(app)
        XCTAssertEqual(shown, ["One's"])
        try await signIn(app, sync, two)
        shown = await visible(app)
        XCTAssertEqual(shown, [])

        one.hidesID = false
        try await signIn(app, sync, one)
        shown = await visible(app)
        XCTAssertEqual(shown, ["One's"])
        one.failDownloadsAfter = 0
        one.hidesID = true
        try await signIn(app, sync, one)
        shown = await visible(app)
        XCTAssertEqual(shown, ["One's"])
        // The id is still known, so a new address is no other account.
        one.hidesID = false
        one.email = "renamed@example.com"
        try await signIn(app, sync, one)
        shown = await visible(app)
        XCTAssertEqual(shown, ["One's"])
    }

    func testTheSameAccountIdOnAnotherServerIsAnotherAccount() async throws {
        meeting(cloud, "One's")
        let (app, sync) = try start()
        await sync.syncNow()
        app.updateSettings { $0.cloudServerURL = FakeCloud.server + "/other" }
        cloud.documents = [:]
        await settle(sync)
        let shown = await visible(app)
        XCTAssertEqual(shown, [])
        XCTAssertEqual(onDisk(), 1)
    }

    /// Without a state that names the new account, the local MCP server would go on serving the last one's documents.
    func testAnAccountThatCantBeSavedGetsNothing() async throws {
        meeting(cloud, "One's")
        let (app, sync) = try start()
        await sync.syncNow()
        let two = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        meeting(two, "Two's")
        FakeCloud.shared = two
        try CredentialStore.save(two.token, account: "openscribe-cloud:cloud.test", rootURL: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        await settle(sync)
        XCTAssertNotNil(sync.error)
        XCTAssertNil(sync.heldAccount)
        var shown = await visible(app)
        XCTAssertEqual(shown, ["One's"], "Still the first account's everywhere")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        await settle(sync)
        shown = await visible(app)
        XCTAssertEqual(shown, [])
        XCTAssertFalse(app.settings.cloudSyncEnabled)
        XCTAssertEqual(two.uploads, 0)
    }

    // MARK: Files from before accounts had folders

    func testFlatFilesGoToTheAccountInTheStateFile() async throws {
        let one = cloud
        for index in 0..<3 { meeting(one, "One's \(index)") }
        one.write(id: "future", title: "?", kind: "whiteboard")
        let (_, sync) = try start()
        await sync.syncNow()
        try flatten()
        XCTAssertEqual(served().count, 3, "Served before the app has run")

        one.failDownloadsAfter = 0
        let (app, moved) = try start()
        var shown = await visible(app)
        XCTAssertEqual(shown.count, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.path).filter { $0.hasSuffix(".json") }, [])
        XCTAssertEqual(onDisk(), 4, "The unknown kind too")
        try await signIn(app, moved, FakeCloud(id: "two", email: "two@example.com", token: "osk_two"))
        shown = await visible(app)
        XCTAssertEqual(shown, [])
        XCTAssertEqual(onDisk(), 4)
    }

    func testAMoveThatStoppedHalfwayIsFinished() async throws {
        let one = cloud
        for index in 0..<4 { meeting(one, "One's \(index)") }
        let (_, sync) = try start()
        await sync.syncNow()
        let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard files.count == 4 else { return XCTFail("Not in a folder of its own") }
        // Two are still where they were. One of them is also in the folder, older there.
        for file in files.prefix(2) { try FileManager.default.moveItem(at: file, to: library.appendingPathComponent(file.lastPathComponent)) }
        try Data(#"{"id":"x","kind":"meeting","title":"Older","createdAt":"2026-11-16T15:09:43Z","body":""}"#.utf8).write(to: files[0])
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: files[0].path)
        let whole = (0..<4).map { "One's \($0)" }
        for state in [[folder.lastPathComponent, ""], nil] {
            try editState { $0["downloads"] = state }
            if state != nil { XCTAssertEqual(served(), whole, "Also before the app runs again") }
            let (app, _) = try start(enabled: false)
            let shown = await visible(app)
            XCTAssertEqual(shown, whole)
            XCTAssertEqual(onDisk(), 4)
        }
    }

    func testDeletionsAnOlderVersionCouldNotApplyAreCaughtUpOn() async throws {
        meeting(cloud, "Stays", id: "stays")
        meeting(cloud, "Goes", id: "goes")
        let (_, sync) = try start()
        await sync.syncNow()
        // The version before this one knows only `CloudLibrary/` itself, and drops what it doesn't know from the state.
        cloud.write(id: "goes", deleted: true)
        try editState { $0["downloads"] = nil; $0["cursor"] = 3 }
        let (app, again) = try start()
        await again.syncNow()
        let shown = await visible(app)
        XCTAssertEqual(shown, ["Stays"])
    }

    // MARK: Unreadable state

    func testAnUnreadableStateFileShowsNobodysMeetingsUntilTheAccountIsKnown() async throws {
        let one = cloud
        meeting(one, "One's")
        let (_, sync) = try start()
        await sync.syncNow()
        try Data("{ not json".utf8).write(to: stateFile)
        XCTAssertEqual(served(), [])
        let (app, again) = try start(enabled: false)
        var shown = await visible(app)
        XCTAssertEqual(shown, [])
        XCTAssertEqual(onDisk(), 1)
        // Another account doesn't get them.
        let two = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        try await signIn(app, again, two)
        shown = await visible(app)
        XCTAssertEqual(shown, [])
        one.failDownloadsAfter = 0
        try await signIn(app, again, one)
        shown = await visible(app)
        XCTAssertEqual(shown, ["One's"])
    }

    func testFlatFilesWithAnUnreadableOrMissingStateGoToNobody() async throws {
        for missing in [false, true] {
            try? FileManager.default.removeItem(at: root)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let one = FakeCloud()
            FakeCloud.shared = one
            meeting(one, "One's")
            let (_, sync) = try start()
            await sync.syncNow()
            try flatten()
            if missing { try FileManager.default.removeItem(at: stateFile) } else { try Data("{ not json".utf8).write(to: stateFile) }
            let two = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
            let (app, again) = try start(signedIn: false, enabled: false)
            try await signIn(app, again, two)
            var shown = await visible(app)
            XCTAssertEqual(shown, [])
            XCTAssertEqual(onDisk(), 1, "Kept")
            // The one they belong to downloads them again.
            try await signIn(app, again, one)
            shown = await visible(app)
            XCTAssertEqual(shown, ["One's"])
        }
    }

    // MARK: Files that go with documents

    func testScreenshotsOfOneAccountAreNotSentToAnother() async throws {
        let one = cloud, two = FakeCloud(id: "two", email: "two@example.com", token: "osk_two")
        let (app, sync) = try start()
        app.updateSettings { $0.cloudSyncScreenshots = true; $0.cloudMediaReviewPending = false }
        try FileManager.default.createDirectory(at: app.store.attachmentsURL, withIntermediateDirectories: true)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: app.store.attachmentURL("one.png"))
        app.store.addCapture(NoteCapture(id: UUID(), createdAt: Date(), title: "", rawText: "", text: "", duration: 0, sourceApplication: nil,
                                         sourceBundleIdentifier: nil, kind: .screenshot, attachment: "one.png", meetingID: nil))
        await sync.syncNow()
        XCTAssertEqual(one.files.count, 1)
        // The other account has a document under the same id.
        let day = try XCTUnwrap(app.store.notes.first)
        meeting(one, "One's", id: "remote")
        await sync.syncNow()
        try await signIn(app, sync, two)
        app.updateSettings { $0.cloudSyncScreenshots = true }
        await settle(sync)
        XCTAssertEqual(two.files, [])
        XCTAssertEqual(two.live, [])
        XCTAssertNil(two.documents[day.id.uuidString])
        let library = ContextLibrary.load(root: root)
        XCTAssertNil(library.attachment(documentID: "remote", id: ContextAttachment.recordingID))
        XCTAssertNil(library.document(id: "remote"))
    }
}
