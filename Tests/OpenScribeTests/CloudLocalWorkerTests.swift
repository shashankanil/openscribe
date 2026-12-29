import CryptoKit
import Network
import OpenScribeContext
import SQLite3
import XCTest
@testable import OpenScribe

/// Two-way sync against the real Worker in `cloud/`, running on this computer. `CloudTwoWayTests` uses a stand-in.
/// Skipped unless OPENSCRIBE_LOCAL_CLOUD is set. Everything is made up and stays in temporary folders: no Cloudflare or
/// Google account is used, users and sign-in codes go straight into the local database, and only 127.0.0.1 is accepted.
///
///     T=$(mktemp -d) && mkdir "$T/home" && cp -R cloud/{src,public,migrations,package.json,tsconfig.json,wrangler.jsonc} "$T"
///     (cd cloud && npm ci --include=optional) && ln -s "$PWD/cloud/node_modules" "$T/node_modules"
///     printf 'GOOGLE_CLIENT_ID=local\nGOOGLE_CLIENT_SECRET=local\nCOOKIE_ENCRYPTION_KEY=%s\n' "$(openssl rand -hex 32)" > "$T/.dev.vars"
///     cd "$T" && export HOME="$T/home" WRANGLER_SEND_METRICS=false   # A subshell or second terminal: no login, nothing left behind.
///     npx wrangler d1 migrations apply openscribe --local --persist-to "$T/state"
///     npx wrangler dev --local --ip 127.0.0.1 --port 8799 --persist-to "$T/state"
///
/// Then, in the repository, with the same $T:
///
///     OPENSCRIBE_LOCAL_CLOUD=http://127.0.0.1:8799 OPENSCRIBE_LOCAL_CLOUD_STATE="$T/state" swift test --filter CloudLocalWorkerTests
///
/// One run at a time per Worker: these tests write into its database file, which fails a request the Worker is in the middle of.
/// It also allows only 60 sign-ins a minute, enough for about three runs.
@MainActor
final class CloudLocalWorkerTests: XCTestCase {
    private var folder: URL!
    private var worker: URL!
    private var database: LocalDatabase!
    private var proxy: LocalProxy!
    private var suites: [String] = []
    private var macs: [Mac] = []

    override func setUp() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["OPENSCRIBE_LOCAL_CLOUD"] else { throw XCTSkip("Needs the Worker running locally") }
        worker = try XCTUnwrap(URL(string: address))
        guard worker.scheme == "http", worker.host == "127.0.0.1", let port = worker.port else {
            throw LocalFailure("OPENSCRIBE_LOCAL_CLOUD must be http://127.0.0.1:<port>")
        }
        let state = try XCTUnwrap(environment["OPENSCRIBE_LOCAL_CLOUD_STATE"], "Set it to the folder given to --persist-to")
        database = try LocalDatabase(state: URL(fileURLWithPath: state))
        proxy = try await LocalProxy(port: port)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-local-cloud-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for mac in macs { mac.app.updateSettings { $0.cloudSyncEnabled = false } }
        macs = []
        proxy?.stop()
        if let folder { try? FileManager.default.removeItem(at: folder) }
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
    }

    // MARK: Accounts

    private struct User {
        let id = "local-" + UUID().uuidString.lowercased()
        var email: String { id + "@example.com" }
    }

    /// What the Worker does after Google has confirmed someone, with a new row if their cloud data was deleted.
    private func register(_ user: User) throws {
        try database.run("INSERT INTO users (id, email, name, created_at, updated_at) VALUES (?1, ?2, 'Local', ?3, ?3) ON CONFLICT (id) DO NOTHING",
                         user.id, user.email, Self.now)
    }

    /// What the Worker does at `/callback`: a one-time code for this challenge.
    private func issueCode(_ user: User, challenge: String, lifetime: Int = 120_000) throws -> String {
        try register(user)
        let code = UUID().uuidString + UUID().uuidString
        try database.run("INSERT INTO app_codes (code_hash, user_id, challenge, expires_at) VALUES (?1, ?2, ?3, ?4)",
                         CloudDocuments.sha256(code), user.id, challenge, Self.now + lifetime)
        return code
    }

    private func issueToken(_ user: User, canRead: Bool) throws -> String {
        try register(user)
        let token = "osk_" + UUID().uuidString
        try database.run("INSERT INTO app_tokens (token_hash, user_id, created_at, can_read) VALUES (?1, ?2, ?3, ?4)",
                         CloudDocuments.sha256(token), user.id, Self.now, canRead ? 1 : 0)
        return token
    }

    private static var now: Int { Int(Date().timeIntervalSince1970 * 1000) }

    // MARK: Devices

    /// The app on a profile of its own, talking to the Worker through the proxy.
    private struct Mac {
        let root: URL
        let defaults: UserDefaults
        let app: AppController
        let cloud: CloudSyncController

        @MainActor var texts: [String] { app.store.notes.map(\.displayText).sorted() }
        @MainActor func text(_ id: UUID) -> String? { app.store.note(withID: id)?.displayText }
        var state: CloudSyncState { CloudSyncState.load(root: root, server: "") }
    }

    private func newMac() throws -> Mac {
        let suite = "openscribe-local-cloud-\(UUID())"
        suites.append(suite)
        return try start(folder.appendingPathComponent(UUID().uuidString), UserDefaults(suiteName: suite)!)
    }

    private func restart(_ mac: Mac) throws -> Mac { try start(mac.root, mac.defaults) }

    private func start(_ root: URL, _ defaults: UserDefaults) throws -> Mac {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = AppController(rootURL: root)
        let cloud = CloudSyncController(dataRoot: root, session: URLSession(configuration: .ephemeral), defaults: defaults)
        app.updateSettings { $0.cloudServerURL = proxy.address; $0.cloudSyncEnabled = false }
        app.store.onNotesRemoved = { [weak cloud] in cloud?.documentsRemoved($0) }
        app.meetings.store.onDeleted = { [weak cloud] in cloud?.documentsRemoved([$0]) }
        cloud.openURL = { _ in }
        cloud.showApp = {}
        cloud.boot(app: app)
        let mac = Mac(root: root, defaults: defaults, app: app, cloud: cloud)
        macs.append(mac)
        return mac
    }

    /// Presses "Sign in" and comes back from the browser with a code. Returns the page that would have opened.
    @discardableResult
    private func signIn(_ mac: Mac, _ user: User, challenge: String? = nil) async throws -> URL {
        var opened: URL?
        mac.cloud.openURL = { opened = $0 }
        mac.cloud.signIn()
        let page = try XCTUnwrap(opened)
        let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        let code = try issueCode(user, challenge: challenge ?? XCTUnwrap(value("code_challenge")))
        mac.cloud.handle(URL(string: "openscribe://auth?code=\(code)&state=\(try XCTUnwrap(value("state")))")!)
        await mac.cloud.signInTask?.value
        return page
    }

    private func signedInMac(_ user: User) async throws -> Mac {
        let mac = try newMac()
        try await signIn(mac, user)
        XCTAssertEqual(mac.cloud.account, .signedIn(email: user.email))
        return mac
    }

    /// One whole sync. Sync is off in between, so the app's own timers can't start one in the middle of a scenario.
    private func sync(_ mac: Mac, failing: Bool = false, file: StaticString = #filePath, line: UInt = #line) async {
        mac.app.updateSettings { $0.cloudSyncEnabled = true }
        while mac.cloud.syncing { await pause(0.01) }
        await mac.cloud.syncNow()
        while mac.cloud.syncing { await pause(0.01) }
        if failing { XCTAssertNotNil(mac.cloud.error, file: file, line: line) } else { XCTAssertNil(mac.cloud.error, file: file, line: line) }
        mac.app.updateSettings { $0.cloudSyncEnabled = false }
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private func write(_ mac: Mac, _ title: String, _ text: String) -> VoiceNote {
        var note = mac.app.store.addManualNote()
        note.title = title
        note.editedText = text
        mac.app.store.updateNote(note)
        return mac.app.store.note(withID: note.id)!
    }

    private func edit(_ mac: Mac, _ id: UUID, _ text: String) throws {
        var note = try XCTUnwrap(mac.app.store.note(withID: id))
        note.editedText = text
        mac.app.store.updateNote(note)
    }

    private func delete(_ mac: Mac, _ id: UUID) throws { mac.app.store.deleteNote(try XCTUnwrap(mac.app.store.note(withID: id))) }

    private func dictate(_ mac: Mac, _ text: String, duration: Double = 1) -> VoiceNote {
        mac.app.store.addNote(rawText: text, cleanedText: text, duration: duration)
    }

    private func meeting(_ mac: Mac, _ title: String, transcript: String = "") throws -> MeetingRecord {
        var meeting = MeetingRecord(title: title, settings: AppSettings())
        meeting.status = .ready
        meeting.duration = 60
        meeting.userNotes = "my notes"
        if !transcript.isEmpty { meeting.segments = [MeetingSegment(id: "one", track: "microphone", start: 0, duration: 60, text: transcript)] }
        try mac.app.meetings.store.save(meeting)
        return meeting
    }

    // MARK: The phone and the Worker's database

    @discardableResult
    private func http(_ method: String, _ path: String, token: String? = nil, json: Any? = nil) async throws -> (status: Int, json: [String: Any]) {
        var request = URLRequest(url: URL(string: worker.absoluteString + path)!)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json { request.httpBody = try JSONSerialization.data(withJSONObject: json) }
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request, delegate: NoRedirects())
        return ((response as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    /// A phone that follows docs/SYNC.md: it writes on top of the revision it downloads first.
    private func phone(_ token: String, _ id: String, title: String = "", body: String = "", tags: [String] = [], deleted: Bool = false,
                       extra: [String: Any] = [:], file: StaticString = #filePath, line: UInt = #line) async throws {
        let base = try await download(token).first { $0["id"] as? String == id }?["rev"] as? Int ?? 0
        let date = ContextDate.string(Date())
        var document: [String: Any] = ["id": id, "kind": "note", "title": title, "body": body, "tags": tags, "deleted": deleted,
                                       "createdAt": date, "updatedAt": date, "baseRev": base]
        document.merge(extra) { $1 }
        let reply = try await http("POST", "/api/v1/documents/batch", token: token, json: ["documents": [document]])
        XCTAssertEqual((reply.json["results"] as? [[String: Any]])?.first?["status"] as? String, "accepted", file: file, line: line)
    }

    private func download(_ token: String) async throws -> [[String: Any]] {
        var documents: [[String: Any]] = [], since = 0
        while true {
            let page = try await http("GET", "/api/v1/documents?since=\(since)&limit=200", token: token)
            guard page.status == 200, let list = page.json["documents"] as? [[String: Any]] else { throw LocalFailure("Download answered \(page.status)") }
            documents += list
            since = page.json["cursor"] as? Int ?? since
            if page.json["hasMore"] as? Bool != true { return documents }
        }
    }

    /// Title, body and so on of what's stored, by id. Read from the database itself.
    private func stored(_ user: User, deleted: Bool = false) throws -> [String: [String: String]] {
        let rows = try database.rows("SELECT id, title, body, tags, rev, two_way, transcript FROM documents WHERE user_id = ?1 AND deleted = ?2", user.id, deleted ? 1 : 0)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"]!, $0) })
    }

    private func bodies(_ user: User) throws -> [String] { try stored(user).values.map { $0["body"]! }.sorted() }

    // MARK: Signing in

    func testCodesAndTokens() async throws {
        let user = User()
        let verifier = String(repeating: "v", count: 48), challenge = CloudSyncController.challenge(for: verifier)
        func trade(_ code: String, _ verifier: String) async throws -> (status: Int, json: [String: Any]) {
            try await http("POST", "/app/token", json: ["code": code, "verifier": verifier])
        }
        let good = try issueCode(user, challenge: challenge)
        let first = try await trade(good, verifier)
        XCTAssertEqual(first.status, 200)
        let me = try await http("GET", "/api/v1/me", token: XCTUnwrap(first.json["token"] as? String))
        // The Worker doesn't send `id` yet; without it the Mac goes by the email address.
        let id = me.json["id"] as? String
        XCTAssertTrue(id == nil || id == user.id)
        XCTAssertEqual(me.json["email"] as? String, user.email)

        let again = try await trade(good, verifier)
        XCTAssertEqual(again.status, 400, "Works once")
        XCTAssertEqual(again.json["error"] as? String, "invalid_grant")
        let guessed = try issueCode(user, challenge: challenge)
        let wrong = try await trade(guessed, String(repeating: "w", count: 48)), late = try await trade(guessed, verifier)
        XCTAssertEqual([wrong.status, late.status], [400, 400], "A wrong verifier uses the code up")
        let expired = try await trade(issueCode(user, challenge: challenge, lifetime: -1), verifier)
        XCTAssertEqual(expired.status, 400)

        // The app itself: the page it opens is one the Worker accepts, and only its own verifier fits.
        let mac = try newMac()
        try await signIn(mac, user, challenge: challenge)
        XCTAssertEqual(mac.cloud.account, .signedOut)
        XCTAssertNotNil(mac.cloud.error)
        let page = try await signIn(mac, user)
        XCTAssertNil(mac.cloud.error)
        XCTAssertEqual(mac.cloud.account, .signedIn(email: user.email))
        XCTAssertEqual(mac.state.account, CloudSyncState.Account(id: id, email: user.email))
        XCTAssertFalse(mac.app.settings.cloudSyncEnabled, "Syncing is a separate choice")
        let login = try await http("GET", "/app/login?" + XCTUnwrap(page.query(percentEncoded: true)))
        XCTAssertEqual(login.status, 302, "On to Google, which this test doesn't follow")
        let tokens = try database.rows("SELECT can_read FROM app_tokens WHERE user_id = ?1", user.id)
        XCTAssertEqual(tokens.map { $0["can_read"] }, ["1", "1"])
    }

    // MARK: Both directions

    func testCreatingEditingAndDeletingInBothDirections() async throws {
        let user = User(), a = try await signedInMac(user), b = try await signedInMac(user), token = try issueToken(user, canRead: true)
        let text = "  Zürich 👩‍👩‍👧 \"quotes\" \\ /slashes/\r\nकल मिलते हैं\n\n\tindented  "
        let mine = write(a, "Mine", text)
        let day = dictate(a, "a dictation", duration: 1.23456789)
        let theirs = UUID().uuidString.lowercased(), odd = "note-\(UUID().uuidString.prefix(8))"
        try await phone(token, theirs, title: "Theirs", body: "from the phone", tags: ["phone", "é"])
        try await phone(token, odd, body: "an id that isn't a UUID")
        await sync(a)
        await sync(b)
        XCTAssertEqual(a.cloud.access, .twoWay)
        XCTAssertEqual(a.app.store.note(withID: UUID(uuidString: theirs))?.tags, ["phone", "é"])
        XCTAssertEqual(b.app.store.note(withID: mine.id)?.displayTitle, "Mine")
        XCTAssertEqual(b.text(mine.id)?.trimmingCharacters(in: .whitespacesAndNewlines), text.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(b.app.store.notes.count, 4)
        XCTAssertNotNil(b.app.store.note(withID: day.id))
        XCTAssertEqual(Set(try stored(user).keys), [mine.id.uuidString, day.id.uuidString, theirs, odd])

        // Nothing changed, also after a restart: nothing is uploaded, and no copies appear.
        proxy.forget()
        await sync(a)
        await sync(b)
        await sync(try restart(a))
        await sync(try restart(b))
        XCTAssertEqual(proxy.uploaded, 0)
        XCTAssertEqual([a, b].map(\.app.store.notes.count), [4, 4])

        // Edits: Mac to Mac and phone, and phone to Macs.
        try edit(a, mine.id, "edited on A")
        try edit(a, UUID(uuidString: theirs)!, "phone note edited on A")
        await sync(a)
        try await phone(token, mine.id.uuidString, title: "Mine, renamed", body: "edited on A, then on the phone")
        for mac in [b, a] { await sync(mac) }
        for mac in [a, b] {
            XCTAssertEqual(mac.app.store.note(withID: mine.id)?.displayTitle, "Mine, renamed")
            XCTAssertEqual(mac.text(mine.id), "edited on A, then on the phone")
            XCTAssertEqual(mac.text(UUID(uuidString: theirs)!), "phone note edited on A")
            XCTAssertEqual(mac.app.store.notes.count, 4)
        }

        // Deletions.
        try delete(b, UUID(uuidString: theirs)!)
        await sync(b)
        XCTAssertNil(try stored(user)[theirs])
        try await phone(token, mine.id.uuidString, deleted: true)
        await sync(a)
        await sync(b)
        for mac in [a, b] {
            XCTAssertNil(mac.app.store.note(withID: mine.id))
            XCTAssertNil(mac.app.store.note(withID: UUID(uuidString: theirs)))
            XCTAssertEqual(mac.app.store.notes.count, 2)
        }
        let gone = try stored(user, deleted: true)
        XCTAssertEqual(Set(gone.keys), [mine.id.uuidString, theirs])
        XCTAssertTrue(gone.values.allSatisfy { $0["body"] == "" && $0["title"] == "" }, "No text is left behind")
    }

    func testEditsTravelWithoutAnyoneAsking() async throws {
        let user = User(), mac = try await signedInMac(user), token = try issueToken(user, canRead: true)
        let theirs = UUID().uuidString
        try await phone(token, theirs, body: "from the phone")
        mac.app.updateSettings { $0.cloudSyncEnabled = true }
        let note = write(mac, "Automatic", "sent by itself")
        for _ in 0..<250 where try stored(user)[note.id.uuidString] == nil { await pause(0.1) }
        XCTAssertEqual(try stored(user)[note.id.uuidString]?["body"], "sent by itself")
        XCTAssertEqual(mac.text(UUID(uuidString: theirs)!), "from the phone")
    }

    // MARK: Conflicts

    func testAConflictKeepsBothTextsEverywhere() async throws {
        let user = User(), a = try await signedInMac(user), b = try await signedInMac(user), token = try issueToken(user, canRead: true)
        let macs = write(a, "Macs", "base"), withPhone = write(a, "Phone", "base")
        await sync(a)
        await sync(b)
        try edit(a, macs.id, "from A")
        try edit(b, macs.id, "from B")
        try edit(a, withPhone.id, "from the Mac")
        try await phone(token, withPhone.id.uuidString, title: "Phone", body: "from the phone")
        await sync(a)
        await sync(b)
        await sync(a)
        let all = ["from A", "from B", "from the Mac", "from the phone"]
        XCTAssertEqual(a.texts, all)
        XCTAssertEqual(b.texts, all)
        XCTAssertEqual(try bodies(user), all)
        XCTAssertEqual(a.text(macs.id), "from A", "The first one there keeps the id")
        XCTAssertEqual(a.text(withPhone.id), "from the phone")
        XCTAssertEqual(try stored(user).values.filter { $0["title"]!.contains("(copy from ") }.count, 2)
    }

    /// The Worker refuses the write itself: the phone gets in between this Mac's download and upload.
    func testAWriteBetweenDownloadAndUploadIsAConflictFromTheWorker() async throws {
        let user = User(), mac = try await signedInMac(user), token = try issueToken(user, canRead: true)
        let note = write(mac, "Plan", "base")
        await sync(mac)
        try edit(mac, note.id, "mac")
        proxy.beforeNextUpload = { [self] in try? await phone(token, note.id.uuidString, title: "Plan", body: "phone") }
        proxy.forget()
        await sync(mac)
        XCTAssertGreaterThan(proxy.requests.filter(\.isUpload).count, 1, "Refused, then decided again in the same sync")
        XCTAssertEqual(mac.texts, ["mac", "phone"])
        XCTAssertEqual(try bodies(user), ["mac", "phone"])
        XCTAssertEqual(mac.text(note.id), "phone")
    }

    func testDeletionAgainstEdit() async throws {
        let user = User(), a = try await signedInMac(user), b = try await signedInMac(user), token = try issueToken(user, canRead: true)
        let one = write(a, "One", "one"), two = write(a, "Two", "two"), three = write(a, "Three", "three"), four = write(a, "Four", "four")
        await sync(a)
        await sync(b)
        try await phone(token, one.id.uuidString, deleted: true) // Edited here meanwhile.
        try edit(a, one.id, "one, edited on A")
        try await phone(token, two.id.uuidString, title: "Two", body: "two, edited on the phone") // Deleted here meanwhile.
        try delete(a, two.id)
        try delete(a, three.id) // The other Mac edits it.
        try edit(b, three.id, "three, edited on B")
        try delete(a, four.id) // Both delete it.
        try delete(b, four.id)
        await sync(a)
        await sync(b)
        await sync(a)
        let all = ["one, edited on A", "three, edited on B", "two, edited on the phone"]
        XCTAssertEqual(a.texts, all)
        XCTAssertEqual(b.texts, all)
        XCTAssertEqual(try bodies(user), all)
        XCTAssertNil(a.app.store.note(withID: one.id), "The deleted id stays deleted")
        XCTAssertNotNil(a.app.store.note(withID: two.id))
        XCTAssertTrue(try stored(user, deleted: true).keys.contains(four.id.uuidString))
    }

    // MARK: Lost replies

    func testUndoingAnEditWhoseReplyWasLost() async throws {
        let user = User(), mac = try await signedInMac(user)
        let note = write(mac, "A", "one")
        proxy.dropNextUploadReply = true // The very first upload, too.
        await sync(mac, failing: true)
        XCTAssertEqual(try bodies(user), ["one"], "It arrived")
        await sync(mac)
        try edit(mac, note.id, "two")
        proxy.dropNextUploadReply = true
        await sync(mac, failing: true)
        XCTAssertEqual(try bodies(user), ["two"])
        try edit(mac, note.id, "one")
        await sync(try restart(mac))
        XCTAssertEqual(try bodies(user), ["one"])

        let running = macs.last!
        XCTAssertEqual(running.texts, ["one"])
        try delete(running, note.id)
        proxy.dropNextUploadReply = true
        await sync(running, failing: true)
        XCTAssertEqual(try bodies(user), [])
        running.app.store.updateNote(note)
        await sync(running)
        XCTAssertEqual(running.texts, ["one"])
        XCTAssertEqual(try stored(user)[note.id.uuidString]?["body"], "one", "Restored under its own id")
        proxy.forget()
        await sync(running)
        XCTAssertEqual(proxy.uploaded, 0)
    }

    // MARK: Many and large

    func testManyNotesInSeveralBatchesAndPages() async throws {
        let user = User(), a = try await signedInMac(user), b = try await signedInMac(user), token = try issueToken(user, canRead: true)
        var notes: [VoiceNote] = []
        for index in 0..<330 { notes.append(write(a, "Note \(index)", "text \(index)")) }
        proxy.forget()
        await sync(a)
        XCTAssertEqual(proxy.requests.filter(\.isUpload).map(\.documents), [150, 150, 30])
        proxy.forget()
        await sync(b)
        XCTAssertEqual(proxy.requests.filter(\.isDownload).map(\.documents), [100, 100, 100, 30])
        XCTAssertEqual(proxy.uploaded, 0, "What was just downloaded isn't sent back")
        XCTAssertEqual(b.texts, a.texts)
        XCTAssertEqual(Set(try stored(user).values.map { $0["rev"]! }).count, 330, "Every write has a revision of its own")

        let date = ContextDate.string(Date())
        let more = (0..<170).map { ["id": UUID().uuidString, "kind": "note", "title": "Phone \($0)", "body": "phone \($0)", "createdAt": date, "updatedAt": date, "baseRev": 0] }
        let reply = try await http("POST", "/api/v1/documents/batch", token: token, json: ["documents": more])
        XCTAssertEqual(reply.json["accepted"] as? Int, 170)
        for note in notes.prefix(160) { try edit(b, note.id, note.displayText + ", edited on B") }
        for note in notes.suffix(5) { try delete(b, note.id) }
        await sync(b)
        await sync(a)
        XCTAssertEqual(a.app.store.notes.count, 495)
        XCTAssertEqual(a.texts, b.texts)
        XCTAssertEqual(a.texts, try bodies(user))
        XCTAssertEqual(a.texts.filter { $0.hasSuffix(", edited on B") }.count, 160)
        XCTAssertFalse(a.app.store.notes.contains { $0.title.contains("copy from") })
    }

    func testLargeNotesAreSplitIntoRequestsAndPagesByWeight() async throws {
        let user = User(), a = try await signedInMac(user), b = try await signedInMac(user)
        for index in 0..<9 { _ = write(a, "Large \(index)", "\(index)" + String(repeating: "x", count: 600_000)) }
        proxy.forget()
        await sync(a)
        XCTAssertGreaterThan(proxy.requests.filter(\.isUpload).count, 1)
        XCTAssertEqual(a.cloud.refusedCount, 0)
        await sync(b)
        XCTAssertGreaterThan(proxy.requests.filter { $0.isDownload && $0.documents > 0 }.count, 1)
        XCTAssertEqual(a.texts, b.texts)
    }

    func testOversizedDocumentsDontBlockOthers() async throws {
        let user = User(), mac = try await signedInMac(user)
        let row = write(mac, "Too large for a row", String(repeating: "r", count: 700_000))
        let request = write(mac, "Too large for a request", String(repeating: "q", count: 5_300_000))
        let title = write(mac, String(repeating: "t", count: 2_001), "title too long")
        for index in 0..<20 { _ = write(mac, "Fine \(index)", "fine \(index)") }
        await sync(mac)
        XCTAssertEqual(try stored(user).count, 20)
        XCTAssertEqual(mac.cloud.refusedCount, 3)
        XCTAssertEqual(mac.app.store.notes.count, 23, "They stay on the Mac")
        proxy.forget()
        await sync(mac)
        XCTAssertEqual(proxy.uploaded, 0, "Not sent again unchanged")
        try edit(mac, row.id, "short now")
        try edit(mac, request.id, "this one too")
        var renamed = title
        renamed.title = "Short"
        mac.app.store.updateNote(renamed)
        await sync(mac)
        XCTAssertEqual(try stored(user).count, 23)
        XCTAssertEqual(mac.cloud.refusedCount, 0)
    }

    func testAVeryLongMeetingIsTrimmedToWhatTheWorkerTakes() async throws {
        let user = User(), mac = try await signedInMac(user)
        let long = try meeting(mac, "All day", transcript: String(repeating: "a long meeting. ", count: 60_000))
        await sync(mac)
        XCTAssertEqual(mac.cloud.refusedCount, 0)
        let transcript = try XCTUnwrap(stored(user)[long.id.uuidString]?["transcript"])
        XCTAssertTrue(transcript.hasSuffix("[Transcript trimmed for sync. The full text is on the Mac.]"))
        XCTAssertGreaterThan(transcript.count, 500_000)
    }

    // MARK: Sessions

    func testAnUploadOnlyTokenThenSigningInAgain() async throws {
        let user = User(), token = try issueToken(user, canRead: true), legacy = try issueToken(user, canRead: false)
        let refused = try await http("GET", "/api/v1/documents?since=0", token: legacy)
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual(refused.json["error"] as? String, "sign_in_again")

        let setup = try newMac()
        try CredentialStore.save(legacy, account: "openscribe-cloud:127.0.0.1", rootURL: setup.root)
        let mac = try restart(setup)
        let mine = write(mac, "Mine", "one"), shared = write(mac, "Shared", "base"), gone = write(mac, "Gone", "gone")
        let theirs = UUID().uuidString
        try await phone(token, theirs, title: "Theirs", body: "from the phone")
        await sync(mac)
        XCTAssertTrue(mac.cloud.needsSignInAgain)
        XCTAssertEqual(try bodies(user), ["base", "from the phone", "gone", "one"])
        XCTAssertNil(mac.app.store.note(withID: UUID(uuidString: theirs)))
        try edit(mac, mine.id, "two")
        try delete(mac, gone.id)
        await sync(mac)
        XCTAssertEqual(try bodies(user), ["base", "from the phone", "two"], "Edits and deletions still go out")

        // Once a phone has written the document, this session can't replace it.
        try await phone(token, shared.id.uuidString, title: "Shared", body: "shared, from the phone")
        try edit(mac, shared.id, "shared, from the Mac")
        await sync(mac)
        XCTAssertEqual(try stored(user)[shared.id.uuidString]?["body"], "shared, from the phone")

        mac.app.updateSettings { $0.cloudSyncEnabled = true }
        try await signIn(mac, user)
        XCTAssertTrue(mac.app.settings.cloudSyncEnabled, "The same account keeps its choice")
        await sync(mac)
        XCTAssertEqual(mac.cloud.access, .twoWay)
        let all = ["from the phone", "shared, from the Mac", "shared, from the phone", "two"]
        XCTAssertEqual(mac.texts, all)
        XCTAssertEqual(try bodies(user), all)
        let old = try await http("GET", "/api/v1/me", token: legacy)
        XCTAssertEqual(old.status, 401, "The old session has ended")
    }

    func testAChangedEmailAddressIsTheSameAccount() async throws {
        let user = User(), mac = try await signedInMac(user)
        _ = write(mac, "A", "a")
        await sync(mac)
        try database.run("UPDATE users SET email = 'renamed-' || email WHERE id = ?1", user.id)
        let restarted = try restart(mac)
        await sync(restarted)
        XCTExpectFailure("GET /api/v1/me has no `id`, so a new address looks like another account and holds the library back", strict: false) {
            XCTAssertEqual(restarted.cloud.heldCount, 0)
        }
        XCTAssertEqual(try bodies(user), ["a"])
        XCTAssertEqual(restarted.texts, ["a"])
    }

    func testDeletingCloudDataThenAnOldCopyArrivesFirst() async throws {
        let user = User(), a = try await signedInMac(user), b = try await signedInMac(user)
        let plan = write(a, "Plan", "version one"), same = write(a, "Same", "same")
        await sync(a)
        await sync(b)
        try edit(a, plan.id, "version two") // The other Mac doesn't see this one.
        await sync(a)
        let deleted = await a.cloud.deleteCloudData()
        XCTAssertTrue(deleted)
        XCTAssertEqual(a.cloud.account, .signedOut)
        for table in ["documents", "app_tokens", "app_codes", "attachments"] {
            XCTAssertEqual(try database.rows("SELECT 1 AS one FROM \(table) WHERE user_id = ?1", user.id).count, 0, table)
        }
        XCTAssertEqual(try database.rows("SELECT 1 AS one FROM users WHERE id = ?1", user.id).count, 0)

        // Every other device is signed out by it, and keeps its notes.
        await sync(b, failing: true)
        XCTAssertEqual(b.cloud.account, .signedOut)
        XCTAssertEqual(b.texts, ["same", "version one"])
        try await signIn(b, user)
        await sync(b)
        XCTAssertEqual(try bodies(user), ["same", "version one"])

        try await signIn(a, user)
        await sync(a)
        await sync(b)
        let all = ["same", "version one", "version two"]
        XCTAssertEqual(a.texts, all, "Nothing newer is replaced, and the same text makes no copy")
        XCTAssertEqual(b.texts, all)
        XCTAssertEqual(try bodies(user), all)
        XCTAssertNotNil(a.app.store.note(withID: same.id))
        proxy.forget()
        await sync(a)
        await sync(b)
        XCTAssertEqual(proxy.uploaded, 0)
    }

    func testTwoAccountsNeverMix() async throws {
        let one = User(), two = User()
        let a = try await signedInMac(one), b = try await signedInMac(two)
        let private1 = write(a, "Private one", "SECRET-ONE"), private2 = write(b, "Private two", "SECRET-TWO")
        _ = dictate(a, "SECRET-ONE dictated")
        _ = try meeting(a, "SECRET-ONE meeting")
        await sync(a)
        await sync(b)
        let phoneTwo = try issueToken(two, canRead: true)
        // The same id in the other account is another document, also when it's deleted.
        try await phone(phoneTwo, private1.id.uuidString, title: "Taken", body: "SECRET-TWO under the same id")
        try await phone(phoneTwo, private1.id.uuidString, deleted: true)
        let removed = try await http("DELETE", "/api/v1/documents/\(private1.id.uuidString)", token: phoneTwo)
        XCTAssertEqual(removed.status, 200)
        await sync(a)
        await sync(b)
        XCTAssertEqual(a.text(private1.id), "SECRET-ONE")
        XCTAssertEqual(b.texts, ["SECRET-TWO"])
        XCTAssertEqual(try stored(one)[private1.id.uuidString]?["body"], "SECRET-ONE")

        // The first Mac changes hands without signing out.
        try await signIn(a, two)
        XCTAssertEqual(a.cloud.account, .signedIn(email: two.email))
        XCTAssertFalse(a.app.settings.cloudSyncEnabled)
        await sync(a)
        XCTAssertEqual(a.cloud.heldCount, 3)
        // The second account had deleted this id, so the text went on under a new one.
        try edit(a, XCTUnwrap(a.app.store.notes.first { $0.displayText == "SECRET-ONE" }).id, "SECRET-ONE, edited later")
        await sync(a)
        await sync(b)
        XCTAssertEqual(a.text(private2.id), "SECRET-TWO", "The second account's own notes do arrive")
        XCTAssertEqual(b.texts, ["SECRET-TWO"])

        // And back again: what came from the second account stays out of the first.
        try await signIn(a, one)
        await sync(a)
        await sync(a)
        for (mine, other) in [(one, "SECRET-TWO"), (two, "SECRET-ONE")] {
            let rows = try database.rows("SELECT title, body, summary, transcript, tags, action_items FROM documents WHERE user_id = ?1", mine.id)
            XCTAssertFalse(rows.isEmpty)
            XCTAssertFalse(rows.contains { $0.values.contains { $0.contains(other) } }, "\(other) is in the other account")
        }
    }

    // MARK: Day notes and meetings

    func testADayNoteEditedElsewhereTwice() async throws {
        let user = User(), mac = try await signedInMac(user), token = try issueToken(user, canRead: true)
        let day = dictate(mac, "first dictation"), id = day.id.uuidString
        await sync(mac)
        let original = try XCTUnwrap(mac.text(day.id))
        try await phone(token, id, title: day.title, body: "PHONE-ONE")
        await sync(mac)
        try await phone(token, id, title: day.title, body: "PHONE-ONE and more")
        await sync(mac)
        XCTAssertEqual(mac.text(day.id), original, "The day itself stays")
        XCTAssertEqual(mac.app.store.notes.count, 2, "Both edits are in one copy")
        XCTAssertEqual(mac.app.store.notes.first { !$0.isDailyNote }?.displayText, "PHONE-ONE and more")

        // This Mac uploads the day again, and then the phone edits that.
        _ = dictate(mac, "second dictation")
        await sync(mac)
        XCTAssertTrue(try XCTUnwrap(stored(user)[id]?["body"]).contains("second dictation"))
        try await phone(token, id, title: "Renamed", body: "PHONE-TWO", tags: ["trip"])
        await sync(mac)
        await sync(mac)
        for text in ["PHONE-ONE and more", "PHONE-TWO"] {
            XCTAssertTrue(mac.texts.contains(text), text)
            XCTAssertTrue(try bodies(user).contains(text), text)
        }
        XCTAssertEqual(mac.app.store.notes.count, 3)
        XCTAssertTrue(try XCTUnwrap(mac.text(day.id)).contains("second dictation"))
        proxy.forget()
        await sync(mac)
        XCTAssertEqual(proxy.uploaded, 0)
    }

    func testAMeetingRecordedHereAndDeletedElsewhere() async throws {
        let user = User(), a = try await signedInMac(user), b = try await signedInMac(user), token = try issueToken(user, canRead: true)
        var standup = try meeting(a, "Standup", transcript: "blue it is")
        await sync(a)
        await sync(b)
        XCTAssertTrue(b.app.meetings.store.meetings.isEmpty)
        XCTAssertEqual(ContextLibrary.load(root: b.root).documents.map(\.title), ["Standup"], "Readable on the other Mac")
        try await phone(token, standup.id.uuidString, deleted: true, extra: ["kind": "meeting"])
        await sync(a)
        await sync(b)
        XCTAssertEqual(a.app.meetings.store.record(standup.id)?.title, "Standup", "The recording stays")
        XCTAssertTrue(ContextLibrary.load(root: b.root).documents.isEmpty)
        standup.userNotes = "changed later"
        try a.app.meetings.store.save(standup)
        await sync(a)
        XCTAssertEqual(try stored(user).count, 0, "And stays out of the cloud")
        try a.app.meetings.store.delete(standup.id)
        await sync(a)
        XCTAssertEqual(try stored(user).count, 0)
    }
}

private struct LocalFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// The file `wrangler dev` keeps the local D1 database in. Every value reads as text.
private final class LocalDatabase {
    private var handle: OpaquePointer?

    init(state: URL) throws {
        let folder = state.appendingPathComponent("v3/d1/miniflare-D1DatabaseObject")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "sqlite" && $0.lastPathComponent != "metadata.sqlite" }
        guard files.count == 1 else { throw LocalFailure("Expected one local database, found \(files.count)") }
        guard sqlite3_open_v2(files[0].path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw LocalFailure("Can't open \(files[0].path)") }
        sqlite3_busy_timeout(handle, 10_000)
    }

    deinit { sqlite3_close(handle) }

    func run(_ sql: String, _ values: Any...) throws { _ = try query(sql, values) }
    func rows(_ sql: String, _ values: Any...) throws -> [[String: String]] { try query(sql, values) }

    private func query(_ sql: String, _ values: [Any]) throws -> [[String: String]] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure }
        for (index, value) in values.enumerated() {
            if let number = value as? Int { sqlite3_bind_int64(statement, Int32(index + 1), Int64(number)) } else {
                sqlite3_bind_text(statement, Int32(index + 1), "\(value)", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        }
        var rows: [[String: String]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW:
                var row: [String: String] = [:]
                for column in 0..<sqlite3_column_count(statement) {
                    row[String(cString: sqlite3_column_name(statement, column))] = sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
                }
                rows.append(row)
            default: throw failure
            }
        }
    }

    private var failure: LocalFailure { LocalFailure(String(cString: sqlite3_errmsg(handle))) }
}

/// Sits between the app and the Worker, passes everything on, and can lose a reply after the Worker has handled the request.
private final class LocalProxy: @unchecked Sendable {
    struct Request {
        var line: String
        /// How many documents were in the upload, or in the page that came back.
        var documents = 0
        var isUpload: Bool { line == "POST /api/v1/documents/batch" }
        var isDownload: Bool { line.hasPrefix("GET /api/v1/documents?") }
    }

    private let listener: NWListener
    private let upstream: String
    private let session: URLSession
    private let queue = DispatchQueue(label: "openscribe.local-proxy")
    private let lock = NSLock()
    private var log: [Request] = []
    private var dropping = false
    private var hook: (@Sendable () async -> Void)?

    var address: String { "http://127.0.0.1:\(listener.port!.rawValue)" }
    var requests: [Request] { lock.withLock { log } }
    /// Documents uploaded since `forget()`.
    var uploaded: Int { requests.filter(\.isUpload).map(\.documents).reduce(0, +) }
    var dropNextUploadReply: Bool {
        get { lock.withLock { dropping } }
        set { lock.withLock { dropping = newValue } }
    }
    var beforeNextUpload: (@Sendable () async -> Void)? {
        get { lock.withLock { hook } }
        set { lock.withLock { hook = newValue } }
    }

    func forget() { lock.withLock { log = [] } }

    init(port: Int) async throws {
        upstream = "http://127.0.0.1:\(port)"
        session = URLSession(configuration: .ephemeral)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            read(connection, Data())
        }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: listener.stateUpdateHandler = nil; done.resume()
                case let .failed(error): listener.stateUpdateHandler = nil; done.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        session.invalidateAndCancel()
    }

    private func read(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, ended, error in
            guard let self, error == nil else { return connection.cancel() }
            let received = received + (data ?? Data())
            if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: received[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let headers = lines.dropFirst().compactMap { line in
                    line.firstIndex(of: ":").map { (String(line[..<$0]), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
                }
                let length = headers.first { $0.0.lowercased() == "content-length" }.flatMap { Int($0.1) } ?? 0
                let body = received[end.upperBound...]
                if body.count >= length {
                    Task { await self.forward(connection, lines[0], headers, Data(body)) }
                    return
                }
            }
            if ended { connection.cancel() } else { read(connection, received) }
        }
    }

    private func forward(_ connection: NWConnection, _ line: String, _ headers: [(String, String)], _ body: Data) async {
        let parts = line.components(separatedBy: " ")
        guard parts.count == 3, let url = URL(string: upstream + parts[1]) else { return connection.cancel() }
        var entry = Request(line: parts[0] + " " + parts[1])
        var request = URLRequest(url: url)
        request.httpMethod = parts[0]
        for (name, value) in headers where !["host", "content-length", "connection", "accept-encoding"].contains(name.lowercased()) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if !body.isEmpty { request.httpBody = body }
        if entry.isUpload, let hook = lock.withLock({ let next = hook; hook = nil; return next }) { await hook() }
        guard let (data, response) = try? await session.data(for: request), let response = response as? HTTPURLResponse else { return connection.cancel() }
        entry.documents = Self.documents(entry.isUpload ? body : data)
        let lost = lock.withLock {
            log.append(entry)
            guard dropping, entry.isUpload else { return false }
            dropping = false
            return true
        }
        if lost { return connection.cancel() }
        let head = "HTTP/1.1 \(response.statusCode) Local\r\nContent-Type: \(response.value(forHTTPHeaderField: "Content-Type") ?? "text/plain")\r\n"
            + "Content-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func documents(_ data: Data) -> Int {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]).flatMap { $0["documents"] as? [Any] }?.count ?? 0
    }
}
