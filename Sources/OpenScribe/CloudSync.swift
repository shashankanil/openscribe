import AppKit
import Combine
import CryptoKit
import Foundation
import OpenScribeContext

extension Notification.Name {
    /// Posted right before downloaded notes are applied, so an open editor saves what it holds first.
    static let cloudSyncWillApply = Notification.Name("OpenScribeCloudSyncWillApply")
}

/// Opt-in two-way sync of notes and meetings with OpenScribe Cloud, which also serves them to LLM clients
/// over remote MCP. Sign-in happens in the browser with Google; `openscribe://auth` brings back a one-time
/// code that only this Mac can trade for an app token. docs/SYNC.md is the contract. `CloudMerge` decides
/// what a downloaded document does, `CloudPlan` what to upload; this class does the network, files and timing.
@MainActor
final class CloudSyncController: ObservableObject {
    enum Account: Equatable {
        case signedOut
        case signingIn
        case signedIn(email: String)
    }

    /// Where OpenScribe Cloud is hosted. Settings can point at a self-hosted Worker instead.
    static let defaultServer = "https://openscribe-cloud.shashankmay6.workers.dev"
    static let callbackScheme = "openscribe"

    @Published private(set) var account: Account = .signedOut
    @Published private(set) var syncing = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var documentCount: Int?
    @Published private(set) var error: String?

    /// Which way documents travel with the current session.
    enum Access: Equatable {
        /// Not known until the next sync.
        case unknown
        case twoWay
        case uploadOnly(Reason)

        enum Reason: Equatable {
            /// The session is from before two-way sync. Uploads go on; signing in again turns on downloads.
            case signInAgain
            /// A self-hosted server without downloads.
            case olderServer
        }
    }

    @Published private(set) var access: Access = .unknown
    /// Documents that were on this Mac before the account or server changed. They don't upload until
    /// `uploadHeldDocuments()`.
    @Published private(set) var held = CloudSyncStatus.Documents()
    var heldCount: Int { held.total }

    struct Refused: Equatable {
        var id: UUID
        var isMeeting: Bool
    }

    /// Documents the server refused as invalid or too large, newest first. Each is sent again once it changes.
    @Published private(set) var refused: [Refused] = []
    var refusedCount: Int { refused.count }
    /// Meetings recorded here that were deleted on another device.
    @Published private(set) var onlyHere: Set<UUID> = []

    var needsSignInAgain: Bool { access == .uploadOnly(.signInAgain) }

    private let dataRoot: URL
    private weak var app: AppController?
    private struct PendingSignIn {
        var state: String
        var verifier: String
        var server: URL
    }
    private var pendingSignIn: PendingSignIn?
    private let defaults: UserDefaults
    private var state: CloudSyncState
    /// The token whose account has been checked against `state`.
    @Published private var verifiedToken: String?
    /// Sign-ins that are finding out whose account it is.
    private var signInsFinishing = 0
    /// True while a download changes the notes, which must not look like an edit.
    private var applying = false
    /// Something changed during a sync, so another one follows.
    private var syncAgain = false
    private var scheduled: Task<Void, Never>?
    private var timer: Timer?
    private var subscriptions = Set<AnyCancellable>()
    private let urlHandler = URLEventHandler()
    private let session: URLSession
    /// Every `openscribe://` link that isn't a sign-in callback (meeting jump links, for example).
    var onOtherURL: (@MainActor (URL) -> Void)?

    init(dataRoot: URL, session: URLSession = .shared, defaults: UserDefaults = .standard) {
        self.dataRoot = dataRoot
        self.session = session
        self.defaults = defaults
        state = CloudSyncState.load(root: dataRoot, server: Self.defaultServer)
    }

    func boot(app: AppController) {
        self.app = app
        urlHandler.onURL = { [weak self] url in self?.handle(url) }
        urlHandler.install()
        if !state.used { state.server = server.absoluteString }
        rememberEmail()
        separateDownloads()
        lastSync = state.lastSync
        publishCounts()
        restoreAccount()
        // Changes to notes or meetings schedule a sync shortly after they settle.
        app.store.objectWillChange
            .sink { [weak self] in if self?.applying == false { self?.scheduleSync(after: 10) } }
            .store(in: &subscriptions)
        // A running meeting changes all the time.
        app.meetings.store.objectWillChange
            .sink { [weak self] in self?.scheduleSync(after: 30) }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleSync(after: 1) } }
            .store(in: &subscriptions)
        let timer = Timer(timeInterval: 5 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scheduleSync(after: 0) }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        if token != nil {
            Task { await refreshAccount() }
            scheduleSync(after: 5)
        }
    }

    var enabled: Bool { app?.settings.cloudSyncEnabled == true }
    var signedIn: Bool { if case .signedIn = account { return true } else { return false } }

    var server: URL {
        let custom = app?.settings.cloudServerURL.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = custom.isEmpty ? Self.defaultServer : custom
        return URL(string: raw.hasSuffix("/") ? String(raw.dropLast()) : raw) ?? URL(string: Self.defaultServer)!
    }

    /// The URL people paste into claude.ai, ChatGPT or Claude Desktop as a custom connector.
    var mcpURL: String { server.appendingPathComponent("mcp").absoluteString }

    // MARK: Sign-in

    private var credentialAccount: String { "openscribe-cloud:\(server.host ?? server.absoluteString)" }
    private var emailKey: String { "cloudAccountEmail:\(server.host ?? "")" }
    private var token: String? {
        let value = CredentialStore.read(account: credentialAccount, rootURL: dataRoot) ?? ""
        return value.isEmpty ? nil : value
    }

    private var usesDefaultServer: Bool { server.absoluteString == Self.defaultServer }

    func signIn() {
        let pending = PendingSignIn(state: Self.randomToken(), verifier: Self.randomToken(48), server: server)
        var components = URLComponents(url: server.appendingPathComponent("app/login"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "redirect_uri", value: "\(Self.callbackScheme)://auth"),
                                  URLQueryItem(name: "state", value: pending.state),
                                  URLQueryItem(name: "code_challenge", value: Self.challenge(for: pending.verifier)),
                                  URLQueryItem(name: "code_challenge_method", value: "S256")]
        guard let url = components?.url else { return }
        pendingSignIn = pending
        account = .signingIn
        error = nil
        openURL(url)
    }

    /// Opens the sign-in page. Replaced in tests.
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Brings OpenScribe back after the browser. Replaced in tests.
    lazy var showApp: () -> Void = { [weak self] in
        NSApp.activate(ignoringOtherApps: true)
        self?.app?.openMainWindow()
    }

    nonisolated static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    func cancelSignIn() {
        pendingSignIn = nil
        if account == .signingIn { restoreAccount() }
    }

    /// Signing in again doesn't end the session there was, so giving up goes back to it.
    private func restoreAccount() {
        account = token == nil ? .signedOut : .signedIn(email: defaults.string(forKey: emailKey) ?? "your account")
    }

    /// `openscribe://auth?code=…&state=…` from the browser after Google sign-in.
    func handle(_ url: URL) {
        guard url.scheme == Self.callbackScheme, url.host == "auth" else { onOtherURL?(url); return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        guard let pending = pendingSignIn, value("state") == pending.state, pending.server == server else {
            error = "That sign-in link didn’t come from this Mac. Try signing in again."
            return
        }
        pendingSignIn = nil
        if let failure = value("error") {
            restoreAccount()
            error = failure == "access_denied" ? nil : "Sign-in didn’t finish (\(failure))."
            return
        }
        if let code = value("code"), !code.isEmpty {
            signInTask = Task { await exchange(code, pending: pending) }
            return
        }
        // A self-hosted server from before one-time codes ignores the challenge and sends the token itself.
        guard !usesDefaultServer, let token = value("token"), !token.isEmpty else {
            restoreAccount()
            error = "Sign-in didn’t return a session. Try again."
            return
        }
        signInTask = Task { await finishSignIn(token: token, fromLink: true) }
    }

    /// Another account took over without signing out first, so what phones got from the last one has to go.
    var onAccountReplaced: (@MainActor () -> Void)?
    /// The end of the last sign-in, for tests.
    private(set) var signInTask: Task<Void, Never>?

    private func exchange(_ code: String, pending: PendingSignIn) async {
        struct Body: Encodable { let code: String; let verifier: String }
        struct Reply: Decodable { let token: String }
        do {
            var request = URLRequest(url: pending.server.appendingPathComponent("app/token"))
            request.httpMethod = "POST"
            request.timeoutInterval = 60
            request.httpBody = try JSONEncoder().encode(Body(code: code, verifier: pending.verifier))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await session.data(for: request)
            try Self.check(response, data: data)
            let token = try JSONDecoder().decode(Reply.self, from: data).token
            // Cancelled, started again or pointed at another server while waiting.
            guard account == .signingIn, pendingSignIn == nil, pending.server == server, !token.isEmpty else { return }
            await finishSignIn(token: token, fromLink: false)
        } catch {
            guard account == .signingIn, pendingSignIn == nil else { return }
            restoreAccount()
            self.error = "Sign-in didn’t finish (\(error.localizedDescription))."
        }
    }

    private func finishSignIn(token: String, fromLink: Bool) async {
        let previous = self.token
        signInsFinishing += 1
        defer { signInsFinishing -= 1 }
        rememberEmail()
        do { try CredentialStore.save(token, account: credentialAccount, rootURL: dataRoot) }
        catch { restoreAccount(); self.error = "Couldn’t save your session: \(error.localizedDescription)"; return }
        defaults.removeObject(forKey: emailKey) // The last session's. This one may be someone else's.
        state.linkToken = fromLink
        try? state.save(root: dataRoot)
        verifiedToken = nil
        access = .unknown
        // The person may be someone else now, so the choices made for the last account wait for the answer.
        let consent = app?.settings
        let accountKnown = state.server == server.absoluteString && state.account != nil
        turnOffUploads()
        account = .signedIn(email: "your account")
        showApp()
        let me = try? await fetchMe(token: token)
        guard self.token == token else { return }
        let same = me.map { me in state.server == server.absoluteString && state.account?.matches(me.account) == true } ?? false
        if previous != nil && !same { onAccountReplaced?() }
        // The same account signed in again: its choices still stand. Without an answer they do too, because nothing
        // moves before `syncNow` has checked the account, and it turns them off for another one.
        if same || (me == nil && accountKnown), let consent {
            app?.updateSettings {
                $0.cloudSyncEnabled = consent.cloudSyncEnabled
                $0.cloudSyncScreenshots = consent.cloudSyncScreenshots
                $0.cloudSyncRecordings = consent.cloudSyncRecordings
            }
        }
        if let me {
            show(me)
            if (try? adopt(me.account)) != nil { verifiedToken = token }
        }
        scheduleSync(after: 0)
        if let previous, previous != token { _ = try? await request("api/v1/logout", method: "POST", token: previous) }
    }

    /// Signing in also enables Phone Link. Library uploads require a separate choice.
    private func turnOffUploads() {
        app?.updateSettings {
            $0.cloudSyncEnabled = false
            $0.cloudSyncScreenshots = false
            $0.cloudSyncRecordings = false
        }
    }

    func signOut() async {
        if let token { _ = try? await request("api/v1/logout", method: "POST", token: token) }
        clearSession()
        app?.updateSettings { $0.cloudSyncEnabled = false }
    }

    /// Removes everything stored in OpenScribe Cloud for this account, then signs out.
    func deleteCloudData() async -> Bool {
        guard let token else { return false }
        do {
            _ = try await request("api/v1/account", method: "DELETE", token: token)
            // Signing in again sends this Mac's library again.
            var empty = CloudSyncState(server: state.server)
            empty.account = state.account
            empty.library = "deleted" // It was used, so another account still doesn't get this one's documents.
            empty.held = state.held
            empty.device = state.device
            empty.downloads = state.downloads
            state = empty
            clearSession()
            app?.updateSettings { $0.cloudSyncEnabled = false }
            return true
        } catch {
            self.error = "Couldn’t delete your cloud data: \(error.localizedDescription)"
            return false
        }
    }

    /// Ends the session and keeps the library, along with what was synced and with whom: signing in to the same
    /// account carries on from there, and another account doesn't get this one's documents.
    private func clearSession() {
        rememberEmail()
        CredentialStore.remove(account: credentialAccount, rootURL: dataRoot)
        defaults.removeObject(forKey: emailKey)
        try? state.save(root: dataRoot)
        verifiedToken = nil
        access = .unknown
        account = .signedOut
        documentCount = nil
        lastSync = nil
    }

    // MARK: Account

    private struct Me: Decodable {
        var id: String?
        var email: String
        var documentCount: Int?
        var account: CloudSyncState.Account { .init(id: id, email: email) }
    }

    private func fetchMe(token: String) async throws -> Me {
        try JSONDecoder().decode(Me.self, from: try await request("api/v1/me", token: token))
    }

    private func show(_ me: Me) {
        defaults.set(me.email, forKey: emailKey)
        account = .signedIn(email: me.email)
        documentCount = me.documentCount
    }

    /// State from before accounts were recorded belongs to the last address seen on that server.
    private func rememberEmail() {
        guard state.account == nil, state.used, let email = defaults.string(forKey: "cloudAccountEmail:\(URL(string: state.server)?.host ?? "")") else { return }
        state.account = .init(id: nil, email: email)
    }

    /// Ties the sync state to an account. Returns false when it was another account's (or server's): then syncing is
    /// a new choice. If anything was synced before, everything already on this Mac is held back too, and nothing of it
    /// uploads until someone asks for it. Throws, and changes nothing, when that can't be saved: the state file also
    /// tells the local MCP server whose downloads to read.
    @discardableResult
    private func adopt(_ account: CloudSyncState.Account) throws -> Bool {
        let serverID = server.absoluteString
        // Synced before with an account nobody remembers: treat it as another one.
        let known = state.account.map { $0.matches(account) } ?? !state.used
        defer { publishCounts() }
        if state.server == serverID && known {
            var next = state
            next.account = account
            // A server that stops sending ids is still talking about the same account.
            if account.id == nil { next.account?.id = state.account?.id }
            // Downloads from before the id was known are in a folder named after the address.
            if state.account?.id == nil || state.downloads == nil {
                let folders = next.account?.folders(server: serverID) ?? []
                next.downloads = folders + (state.downloads ?? (state.account == nil ? [] : [CloudDownloads.shared])).filter { !folders.contains($0) }
            }
            if next != state { try next.save(root: dataRoot) }
            state = next
            gatherDownloads()
            return true
        }
        let changed = state.used || !state.held.isEmpty || !known
        gatherDownloads() // While these are still known to be the last account's.
        let next = state.switched(server: serverID, account: account, existing: localKeys())
        try next.save(root: dataRoot)
        state = next
        lastSync = nil
        onLibrarySwitched?()
        gatherDownloads()
        return !changed
    }

    /// Moves files from before accounts had folders into the folder of the account they were downloaded for. The state
    /// names both places until that's done, so nothing is missing in between or after a crash.
    private func separateDownloads() {
        guard state.downloads == nil else { gatherDownloads(); return }
        let hasFiles = CloudDownloads.hasDocuments(in: CloudDownloads.shared, of: dataRoot)
        // The remembered address says whose an unreadable state was, but only on the server it belongs to.
        let owner = state.library == CloudSyncState.unreadable && state.server != server.absoluteString ? nil : state.account
        if let folders = owner?.folders(server: state.server), let current = folders.first {
            // An older version ran in between and couldn't see this folder, so it may have missed deletions.
            if CloudDownloads.hasDocuments(in: current, of: dataRoot) { state.cursor = 0 }
            state.downloads = folders + [CloudDownloads.shared]
        } else {
            // Nobody knows whose these are, so no account gets them. Everything in the cloud is downloaded again.
            do { try CloudDownloads.move(from: CloudDownloads.shared, to: CloudDownloads.unknown, in: dataRoot) } catch { return }
            state.downloads = state.account?.folders(server: state.server) ?? []
        }
        if hasFiles || FileManager.default.fileExists(atPath: dataRoot.appendingPathComponent(CloudSyncState.fileName).path) {
            do { try state.save(root: dataRoot) } catch { return }
        }
        gatherDownloads()
    }

    /// Finishes moving this account's downloads into one folder. Whatever can't move now is still found, and tried again.
    private func gatherDownloads() {
        guard let folders = state.downloads, folders.count > 1 else { return }
        do {
            for folder in folders.dropFirst() { try CloudDownloads.move(from: folder, to: folders[0], in: dataRoot) }
            var next = state
            next.downloads = [folders[0]]
            if FileManager.default.fileExists(atPath: dataRoot.appendingPathComponent(CloudSyncState.fileName).path) { try next.save(root: dataRoot) }
            state = next
        } catch {}
        onDownloaded?()
    }

    private func localKeys() -> Set<String> {
        let meetings = (try? FileManager.default.contentsOfDirectory(atPath: dataRoot.appendingPathComponent("Meetings").path)) ?? []
        return Set((app?.store.notes ?? []).map(\.id.uuidString)).union(meetings.compactMap { UUID(uuidString: $0)?.uuidString })
    }

    /// The account that held documents would go to. Nil until the server has said whose session this is.
    var heldAccount: String? {
        guard case let .signedIn(email) = account, let verifiedToken, verifiedToken == token, state.server == server.absoluteString else { return nil }
        return email
    }

    /// The person wants what was here before the account changed in this account too.
    func uploadHeldDocuments() {
        guard heldAccount != nil else { return }
        state.held = []
        try? state.save(root: dataRoot)
        publishCounts()
        scheduleSync(after: 0)
    }

    private func publishCounts() {
        let notes = Set((app?.store.notes ?? []).map(\.id)), meetings = Set((app?.meetings.store.meetings ?? []).map(\.id))
        let waiting = state.held.compactMap(UUID.init(uuidString:))
        let held = CloudSyncStatus.Documents(notes: waiting.filter(notes.contains).count, meetings: waiting.filter(meetings.contains).count)
        let refused = state.entries.filter { $0.value.rejected != nil && $0.value.rejected != $0.value.hash && $0.value.deleted != true }
            .sorted { $0.value.createdAt == $1.value.createdAt ? $0.key < $1.key : $0.value.createdAt > $1.value.createdAt }
            .compactMap { UUID(uuidString: $0.key) }.filter { notes.contains($0) || meetings.contains($0) }
            .map { Refused(id: $0, isMeeting: meetings.contains($0)) }
        let onlyHere = Set(state.entries.filter { $0.value.kept != nil }.compactMap { UUID(uuidString: $0.key) }).intersection(meetings)
        if self.held != held { self.held = held }
        if self.refused != refused { self.refused = refused }
        if self.onlyHere != onlyHere { self.onlyHere = onlyHere }
    }

    /// How many of these notes disappear from the person's other devices when they're deleted here.
    func deletedElsewhere(_ ids: [UUID]) -> Int {
        // A server without downloads has no other devices to tell, and without an address the account isn't known yet.
        // While sync is paused a deletion waits, and still reaches them once it's turned on.
        guard signedIn, state.server == server.absoluteString, access != .uploadOnly(.olderServer),
              defaults.string(forKey: emailKey) != nil else { return 0 }
        return ids.filter { !state.held.contains($0.uuidString) && state.entries[$0.uuidString]?.deletionTravels == true }.count
    }

    /// With sync off, this is the only thing that finds out whose session this is.
    func checkAccount() async {
        if signedIn, heldAccount == nil { await refreshAccount() }
    }

    private func refreshAccount() async {
        guard let token else { return }
        let server = server
        do {
            let me = try await fetchMe(token: token)
            guard self.token == token, self.server == server, signedIn else { return }
            show(me)
            // Signing in and syncing check the account themselves, along with what depends on the answer.
            guard !syncing, signInsFinishing == 0, verifiedToken != token || state.server != server.absoluteString else { return }
            let same = try adopt(me.account)
            verifiedToken = token
            if !same { turnOffUploads() }
        } catch let failure as CloudError where failure == .unauthorized {
            sessionEnded(token)
        } catch {
            // Offline or server trouble: keep the session and try again later.
        }
    }

    private func sessionEnded(_ token: String) {
        guard self.token == token else { return } // Someone signed in again meanwhile.
        clearSession()
        error = "Your OpenScribe Cloud session ended. Sign in again to keep syncing."
    }

    // MARK: Sync

    func scheduleSync(after seconds: Double) {
        guard enabled, signedIn else { return }
        scheduled?.cancel()
        scheduled = Task { @MainActor [weak self] in
            if seconds > 0 { do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return } }
            guard let self, !Task.isCancelled else { return }
            // On its own, so the next change can't cancel a sync that's under way.
            scheduled = nil
            Task { await self.syncNow() }
        }
    }

    var hasScheduledSync: Bool { scheduled != nil }

    /// Someone deleted these on this Mac: the only thing that deletes a document in the cloud.
    func documentsRemoved(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids { state.markDeleted(id.uuidString) }
        if state.used { try? state.save(root: dataRoot) }
        publishCounts()
        scheduleSync(after: 10)
    }

    /// The session a sync started with. Signing out, switching or turning sync off stops the sync at the next step.
    private struct Run {
        let token: String
        let server: URL
    }

    private struct Stopped: Error {}

    private func check(_ run: Run) throws {
        guard enabled, token == run.token, server == run.server else { throw Stopped() }
    }

    func syncNow() async {
        guard enabled, let token else { return }
        guard !syncing else { syncAgain = true; return }
        syncing = true
        syncAgain = false
        let initialMedia = mediaPreferences
        defer {
            syncing = false
            publishCounts()
            if initialMedia != mediaPreferences { scheduleSync(after: 0) }
            else if syncAgain { scheduleSync(after: 10) }
        }
        do {
            let run = Run(token: token, server: server)
            if verifiedToken != token || state.server != server.absoluteString {
                let me = try await fetchMe(token: token)
                try check(run)
                show(me)
                let same = try adopt(me.account)
                verifiedToken = token
                guard same else {
                    // Another account's library: syncing with it is a new choice.
                    turnOffUploads()
                    return
                }
            }
            // Notes that couldn't be read or saved must not be compared with the cloud.
            guard app?.store.canSyncNotes == true else { throw CocoaError(.fileWriteUnknown) }

            var changed = false
            for _ in 0..<4 {
                access = try await download(run)
                let result = try await upload(run)
                changed = changed || result.sent
                // A conflict means the server has something newer: get it and decide again.
                guard result.conflict, access == .twoWay else { break }
            }
            let library = await localLibrary()
            try check(run)
            let mediaWarning = try await syncMedia(library, run: run)
            try check(run)
            state.lastSync = Date()
            try state.save(root: dataRoot)
            lastSync = state.lastSync
            error = mediaWarning
            if changed || mediaChanged { await refreshAccount() }
        } catch is Stopped {
        } catch let failure as CloudError where failure == .unauthorized {
            sessionEnded(token)
        } catch {
            self.error = "Sync paused: \(error.localizedDescription). It will retry automatically."
        }
    }

    /// Reading and hashing every document happens off the main thread.
    private func localLibrary() async -> ContextLibrary {
        let root = dataRoot
        return await Task.detached(priority: .utility) { ContextLibrary.loadForSync(root: root) }.value
    }

    /// Downloads and applies everything new. Stops where it is on any failure; the cursor only moves past pages that are saved.
    private func download(_ run: Run) async throws -> Access {
        var checkedMissing = false
        var restarts = 0
        while true {
            try check(run)
            let since = state.cursor
            let data: Data
            do {
                data = try await request("api/v1/documents", query: ["since": "\(since)", "limit": "100"], token: run.token)
            } catch CloudError.server(403, "sign_in_again") {
                return .uploadOnly(.signInAgain)
            } catch CloudError.server(404, _) where !usesDefaultServer {
                return .uploadOnly(.olderServer)
            }
            try check(run)
            // This token was in a link other apps could see, so it stays an uploading one.
            if state.linkToken { return .uploadOnly(.signInAgain) }
            guard let page = await Task.detached(priority: .utility, operation: { ServerPage(data, since: since) }).value else {
                throw URLError(.cannotParseResponse)
            }
            if let library = page.library, library != state.library {
                if state.library != nil { state.startOver(library: library) } else { state.adopt(library: library) }
                if state.cursor < since {
                    // This page only has what follows a cursor that no longer means anything.
                    restarts += 1
                    guard restarts < 4 else { throw URLError(.cannotParseResponse) }
                    continue
                }
            }
            if !checkedMissing {
                checkedMissing = true
                forgetMissing()
                if state.cursor < since { continue }
            }
            let meetings = await recordings(for: page.documents)
            try check(run)
            guard state.cursor == since else { continue }
            try apply(page, meetings: meetings)
            if !page.hasMore { return .twoWay }
        }
    }

    private func forgetMissing() {
        let notes = Set((app?.store.notes ?? []).map(\.id.uuidString))
        let root = dataRoot
        state.forgetMissing { key, entry in
            entry.kind == ContextDocument.Kind.note.rawValue ? notes.contains(key) : Self.recordingExists(root: root, id: key)
        }
    }

    nonisolated private static func recordingExists(root: URL, id: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("Meetings/\(id)").path)
    }

    /// The meetings in a page that were recorded on this Mac, as they are now.
    private func recordings(for documents: [ServerDocument]) async -> [String: CloudMerge.Local] {
        let root = dataRoot
        return await Task.detached(priority: .utility) {
            var found: [String: CloudMerge.Local] = [:]
            for document in documents {
                guard let id = UUID(uuidString: document.id)?.uuidString, Self.recordingExists(root: root, id: id) else { continue }
                found[id] = ContextLibrary.meetingDocument(root: root, id: id).map { .init($0, owner: .recording) }
                    ?? .init(hash: "unreadable", content: "", body: "", owner: .recording)
            }
            return found
        }.value
    }

    /// Saves one page: the read-only documents, then the notes, then the state with the new cursor. A crash in between
    /// only means the page is applied again, which changes nothing.
    private func apply(_ page: ServerPage, meetings: [String: CloudMerge.Local]) throws {
        guard let app else { throw Stopped() }
        if !page.documents.isEmpty { NotificationCenter.default.post(name: .cloudSyncWillApply, object: nil) }
        // Nothing below waits, so no edit can come between deciding and saving.
        guard app.store.canSyncNotes else { throw CocoaError(.fileWriteUnknown) }
        var work = CloudApply(notes: app.store.notes, state: state, meetings: meetings, deviceName: app.phoneLink.macName)
        work.apply(page.documents)
        try saveDownloaded(work.stored)
        if work.notesChanged {
            applying = true
            defer { applying = false }
            guard app.store.applySynced(work.notes, moved: work.moved) else { throw CocoaError(.fileWriteUnknown) }
            app.objectWillChange.send()
        }
        var next = work.state
        next.cursor = page.cursor
        try next.save(root: dataRoot)
        state = next
    }

    /// Files in `CloudLibrary/` changed.
    var onDownloaded: (@MainActor () -> Void)?
    /// Another account's downloads are the current ones now.
    var onLibrarySwitched: (@MainActor () -> Void)?

    private func saveDownloaded(_ documents: [String: Data?]) throws {
        defer { if !documents.isEmpty { onDownloaded?() } }
        guard !documents.isEmpty else { return }
        guard let name = state.downloads?.first else { throw CocoaError(.fileWriteUnknown) }
        let folder = CloudDownloads.folder(name, in: dataRoot)
        for (id, data) in documents {
            let url = folder.appendingPathComponent(CloudDocuments.sha256(id) + ".json")
            if let data {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    private func upload(_ run: Run) async throws -> (sent: Bool, conflict: Bool) {
        let twoWay = access == .twoWay
        let library = await localLibrary()
        try check(run)
        let notes = Dictionary((app?.store.notes ?? []).map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        let root = dataRoot
        let uploads = CloudPlan.uploads(library: library, state: &state, twoWay: twoWay, now: Date(),
                                        isHere: { notes[$0] != nil || Self.recordingExists(root: root, id: $0) },
                                        timelineStamp: { notes[$0].flatMap { $0.isDailyNote ? CloudDocuments.timelineStamp($0) : nil } })
        let batches = CloudPlan.batches(uploads)
        var conflict = false
        for batch in batches {
            if try await send(batch, run: run) { conflict = true }
        }
        return (!batches.isEmpty, conflict)
    }

    private func hasNote(_ key: String) -> Bool { app?.store.note(withID: UUID(uuidString: key)) != nil }

    /// Uploads one batch and records each document's outcome. Returns true if the server has something newer.
    private func send(_ batch: [CloudUpload], run: Run) async throws -> Bool {
        try check(run)
        // Batches are planned up front, and since then a document may have been deleted here, or a deleted note restored.
        let batch = batch.filter { $0.document.deleted ? !hasNote($0.key) : hasNote($0.key) || Self.recordingExists(root: dataRoot, id: $0.key) }
        guard !batch.isEmpty else { return false }
        CloudPlan.willSend(batch, state: &state)
        try state.save(root: dataRoot)
        var outcomes: [CloudPlan.Outcome?]
        do {
            let body = try JSONEncoder().encode(["documents": batch])
            let data = try await request("api/v1/documents/batch", method: "POST", token: run.token, body: body)
            outcomes = try BatchReply.outcomes(data, for: batch)
        } catch CloudError.server(413, _) {
            // One document too large to accept mustn't hold up the others.
            guard batch.count == 1 else {
                let half = batch.count / 2
                let first = try await send(Array(batch[..<half]), run: run)
                let second = try await send(Array(batch[half...]), run: run)
                return first || second
            }
            outcomes = [.refused]
        }
        guard server == run.server, token == run.token else { throw Stopped() }
        for (upload, outcome) in zip(batch, outcomes) {
            if let outcome { CloudPlan.record(upload, outcome: outcome, state: &state) }
        }
        try state.save(root: dataRoot) // After each batch, so an interruption resumes, not restarts.
        return outcomes.contains { if case .conflict = $0 { return true } else { return false } }
    }

    // MARK: Media

    /// Progress of the current media upload, for the settings page.
    @Published private(set) var mediaProgress: String?
    private var mediaChanged = false

    struct MediaWork: Sendable, Equatable {
        var uploads: [ContextAttachment]
        var deletions: [String]
    }

    nonisolated static func mediaKey(_ attachment: ContextAttachment) -> String { "\(attachment.documentID)/\(attachment.id)" }

    /// Which attachments to upload or remove. Only documents the server already has are considered,
    /// and a file is re-sent only when its source files change. Screenshots go first: they're small.
    /// A file is removed when its type is turned off, or when its note is here and no longer lists it (`listed`);
    /// a note or file that's merely missing removes nothing.
    nonisolated static func planMedia(_ attachments: [String: [ContextAttachment]], state: SyncState,
                                      screenshots: Bool, recordings: Bool, listed: [String: Set<String>] = [:]) -> MediaWork {
        let media = state.media ?? [:]
        var wanted: [String: ContextAttachment] = [:]
        for (documentID, items) in attachments where state.entries[documentID]?.onServer == true {
            for item in items where item.kind == .screenshot ? screenshots : recordings {
                wanted[mediaKey(item)] = item
            }
        }
        let uploads = wanted.values.filter { media[mediaKey($0)]?.stamp != $0.sourceStamp }
            .sorted { ($0.kind == .screenshot ? 0 : 1, $0.createdAt) < ($1.kind == .screenshot ? 0 : 1, $1.createdAt) }
        // Documents that were deleted take their files with them on the server; just forget those.
        let deletions = media.keys.filter { key in
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            guard wanted[key] == nil, parts.count == 2, state.entries[parts[0]]?.onServer == true else { return false }
            if parts[1] == ContextAttachment.recordingID { return !recordings }
            return !screenshots || listed[parts[0]].map { !$0.contains(parts[1]) } ?? false
        }.sorted()
        return MediaWork(uploads: uploads, deletions: deletions)
    }

    private struct MediaPreferences: Equatable {
        let screenshots: Bool
        let recordings: Bool
    }

    private var mediaPreferences: MediaPreferences? {
        guard let settings = app?.settings, enabled, signedIn, !settings.cloudMediaReviewPending else { return nil }
        return MediaPreferences(screenshots: settings.cloudSyncScreenshots, recordings: settings.cloudSyncRecordings)
    }

    /// Returns a warning to show when some files couldn't be uploaded.
    private func syncMedia(_ library: ContextLibrary, run: Run) async throws -> String? {
        let token = run.token
        mediaChanged = false
        defer { mediaProgress = nil }
        // Forget files whose document is gone; the server removed them with the document.
        state.media = (state.media ?? [:]).filter { state.entries[String($0.key.split(separator: "/").first ?? "")]?.onServer == true }
        guard let preferences = mediaPreferences, self.token == token, state.server == server.absoluteString else { return nil }
        let work = Self.planMedia(library.attachments, state: state, screenshots: preferences.screenshots,
                                  recordings: preferences.recordings, listed: library.screenshotReferences)
        for key in work.deletions {
            guard preferences == mediaPreferences, self.token == token else { return nil }
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            _ = try await request("api/v1/attachments/\(Self.pathComponent(state.entries[parts[0]]?.id ?? parts[0]))/\(Self.pathComponent(parts[1]))", method: "DELETE", token: token)
            guard self.token == token, server == run.server else { return nil }
            state.media?.removeValue(forKey: key)
            mediaChanged = true
            try state.save(root: dataRoot)
        }
        var warning: String?
        for (index, attachment) in work.uploads.enumerated() {
            guard preferences == mediaPreferences, self.token == token else { return warning }
            mediaProgress = work.uploads.count > 1 ? "Uploading files (\(index + 1) of \(work.uploads.count))" : "Uploading a file"
            let key = Self.mediaKey(attachment)
            let stamp = attachment.sourceStamp
            let encoded: CloudMedia.Encoded
            do {
                encoded = try await Task.detached(priority: .utility) { try await CloudMedia.encode(attachment) }.value
            } catch {
                guard self.token == token, server == run.server else { return warning }
                // An unreadable file won't get better by retrying; try again when it changes.
                state.media = (state.media ?? [:]).merging([key: .init(stamp: stamp, sha256: "", bytes: 0)]) { $1 }
                try state.save(root: dataRoot)
                continue
            }
            defer { try? FileManager.default.removeItem(at: encoded.url) }
            guard self.token == token, server == run.server else { return warning }
            if let existing = state.media?[key], existing.sha256 == encoded.sha256 {
                state.media?[key]?.stamp = stamp // Same bytes as last time.
                try state.save(root: dataRoot)
                continue
            }
            guard encoded.bytes <= CloudMedia.maximumUploadBytes else {
                state.media = (state.media ?? [:]).merging([key: .init(stamp: stamp, sha256: "", bytes: 0)]) { $1 }
                try state.save(root: dataRoot)
                continue
            }
            do {
                guard preferences == mediaPreferences, self.token == token else { return warning }
                try await upload(attachment, encoded: encoded, token: token)
            } catch let CloudError.server(status, message) where status == 413 {
                if message == "quota_exceeded" {
                    return "OpenScribe Cloud storage is full, so new screenshots and recordings aren’t uploading. Notes and meetings still sync."
                }
                warning = "A file was too large to upload."
                continue
            } catch let CloudError.server(status, _) where status == 404 || status == 415 || status == 400 {
                continue // The document isn't on the server yet, or the file was refused; retry on the next sync.
            }
            // Signing out or deleting the cloud data meanwhile ended what this belongs to.
            guard self.token == token, server == run.server else { return warning }
            var media = state.media ?? [:]
            media[key] = .init(stamp: stamp, sha256: encoded.sha256, bytes: encoded.bytes)
            state.media = media
            mediaChanged = true
            try state.save(root: dataRoot)
        }
        return warning
    }

    private func upload(_ attachment: ContextAttachment, encoded: CloudMedia.Encoded, token: String) async throws {
        let path = "api/v1/attachments/\(Self.pathComponent(state.entries[attachment.documentID]?.id ?? attachment.documentID))/\(Self.pathComponent(attachment.id))"
        var request = URLRequest(url: server.appendingPathComponent(path))
        request.httpMethod = "PUT"
        request.setValue("1", forHTTPHeaderField: "X-OpenScribe-Media-Opt-In")
        request.timeoutInterval = 600
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(encoded.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(attachment.kind.rawValue, forHTTPHeaderField: "X-OpenScribe-Kind")
        request.setValue(encoded.sha256, forHTTPHeaderField: "X-OpenScribe-Sha256")
        request.setValue(ContextDate.string(attachment.createdAt), forHTTPHeaderField: "X-OpenScribe-Created-At")
        if attachment.durationSeconds > 0 { request.setValue(String(format: "%.1f", attachment.durationSeconds), forHTTPHeaderField: "X-OpenScribe-Duration") }
        let caption = String(attachment.caption.prefix(500))
        if !caption.isEmpty, let encodedCaption = caption.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            request.setValue(encodedCaption, forHTTPHeaderField: "X-OpenScribe-Caption")
        }
        let (data, response) = try await session.upload(for: request, fromFile: encoded.url)
        try Self.check(response, data: data)
    }

    nonisolated private static func pathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_."))) ?? value
    }

    typealias SyncState = CloudSyncState

    // MARK: Networking

    enum CloudError: LocalizedError, Equatable {
        case unauthorized
        case server(Int, String)

        var errorDescription: String? {
            switch self {
            case .unauthorized: return "Signed out"
            case let .server(code, message): return message.isEmpty ? "OpenScribe Cloud returned \(code)" : message
            }
        }
    }

    private struct BatchReply: Decodable {
        struct Result: Decodable { let status: String; let rev: Int? }
        struct Failure: Decodable { let index: Int }
        var results: [Result]?
        var errors: [Failure]?

        /// One outcome per document, in order. Nil means the server kept something newer from an upload without a
        /// `baseRev`, so the document isn't synced.
        static func outcomes(_ data: Data, for batch: [CloudUpload]) throws -> [CloudPlan.Outcome?] {
            let reply = try JSONDecoder().decode(BatchReply.self, from: data)
            let twoWay = batch.contains { $0.baseRev != nil }
            guard let results = reply.results, results.count == batch.count else {
                // Servers from before revisions only list what they refused.
                guard !twoWay, reply.results == nil else { throw URLError(.cannotParseResponse) }
                let failed = Set((reply.errors ?? []).map(\.index))
                return batch.indices.map { failed.contains($0) ? .refused : .accepted(rev: nil) }
            }
            return try results.map { result in
                switch result.status {
                case "accepted":
                    if twoWay && (result.rev ?? 0) <= 0 { throw URLError(.cannotParseResponse) }
                    return .accepted(rev: result.rev)
                case "conflict", "stale": return twoWay ? .conflict(rev: result.rev ?? 0) : nil
                case "invalid": return .refused
                default: throw URLError(.cannotParseResponse)
                }
            }
        }
    }

    // MARK: Phone Link (docs/PHONE-LINK.md, "OpenScribe Cloud: relay and images")

    /// The server and app token for Phone Link's relay and images, or nil when not signed in with Google.
    var linkAccess: (server: URL, token: String)? {
        guard account != .signedOut, let token else { return nil } // Signing in again keeps the current session until it's replaced.
        return (server, token)
    }

    /// A token for one paired phone, tied to this account. Minting again revokes the phone's previous token.
    func mintPhoneToken(deviceID: String, name: String) async throws -> String {
        guard let token else { throw CloudError.unauthorized }
        struct Body: Encodable { let deviceId: String; let name: String }
        struct Reply: Decodable { let token: String }
        let data = try await request("api/v1/link/devices", method: "POST", token: token,
                                     body: try JSONEncoder().encode(Body(deviceId: deviceID, name: name)))
        return try JSONDecoder().decode(Reply.self, from: data).token
    }

    func revokePhoneToken(deviceID: String) async {
        guard let token else { return }
        _ = try? await request("api/v1/link/devices/\(Self.pathComponent(deviceID))", method: "DELETE", token: token)
    }

    /// Stores an encrypted clipboard image for two days and returns its id.
    func uploadLinkBlob(_ blob: Data) async throws -> String {
        guard let token else { throw CloudError.unauthorized }
        var request = URLRequest(url: server.appendingPathComponent("api/v1/link/blobs"))
        request.httpMethod = "PUT"
        request.timeoutInterval = 120
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: request, from: blob)
        try Self.check(response, data: data)
        struct Reply: Decodable { let id: String }
        return try JSONDecoder().decode(Reply.self, from: data).id
    }

    func downloadLinkBlob(_ id: String) async throws -> Data {
        guard let token else { throw CloudError.unauthorized }
        return try await request("api/v1/link/blobs/\(Self.pathComponent(id))", token: token)
    }

    /// Uploads the encrypted snapshot and, when given, the audio encrypted with the same key.
    func shareMeeting(_ id: UUID, snapshot: MeetingShare, audio: URL? = nil) async throws -> URL {
        guard !snapshot.isEmpty || audio != nil, server.scheme == "https" else {
            throw CloudError.server(400, "Select content and use an HTTPS server to share.")
        }
        guard let token else { throw CloudError.unauthorized }
        let origin = server
        let key = SymmetricKey(size: .bits256)
        var snapshot = snapshot
        var sealedAudio: Data?
        if let audio {
            let plain = try Data(contentsOf: audio)
            guard let box = try AES.GCM.seal(plain, using: key).combined else { throw URLError(.cannotCreateFile) }
            guard box.count <= CloudMedia.maximumUploadBytes else {
                throw CloudError.server(413, "The audio is too long for a link. Save the audio file instead.")
            }
            sealedAudio = box
            snapshot.audio = .init(type: "audio/mp4", bytes: box.count)
        }
        let envelope = try snapshot.seal(key: key)
        let data = try await request("api/v1/shares/\(id.uuidString)", method: "PUT", token: token,
                                     body: envelope.body, contentType: "text/plain")
        if let sealedAudio {
            do {
                _ = try await request("api/v1/shares/\(id.uuidString)/audio", method: "PUT", token: token,
                                      body: sealedAudio, contentType: "application/octet-stream", timeout: 900)
            } catch {
                // Don't leave a link that promises audio it can't play.
                try? await revokeMeetingLink(id)
                throw error
            }
        }
        struct Reply: Decodable { let slug: String }
        let slug = try JSONDecoder().decode(Reply.self, from: data).slug
        guard slug.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil,
              var components = URLComponents(url: origin.appendingPathComponent("share/\(slug)"), resolvingAgainstBaseURL: false)
        else { throw URLError(.badServerResponse) }
        components.fragment = envelope.fragment
        guard let url = components.url else { throw URLError(.badURL) }
        return url
    }

    func revokeMeetingLink(_ id: UUID) async throws {
        guard server.scheme == "https", let token else { throw CloudError.unauthorized }
        _ = try await request("api/v1/shares/\(id.uuidString)", method: "DELETE", token: token)
    }

    private func request(_ path: String, query: [String: String] = [:], method: String = "GET", token: String, body: Data? = nil,
                         contentType: String = "application/json", timeout: TimeInterval = 60) async throws -> Data {
        var url = server.appendingPathComponent(path)
        if !query.isEmpty { url.append(queryItems: query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data: data)
        return data
    }

    private static func check(_ response: URLResponse, data: Data) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw CloudError.unauthorized }
        guard (200..<300).contains(status) else {
            struct Message: Decodable { let error: String? }
            throw CloudError.server(status, (try? JSONDecoder().decode(Message.self, from: data))?.error ?? "")
        }
    }

    private static func randomToken(_ count: Int = 24) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    nonisolated private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    // MARK: Local MCP

    /// The bundled stdio MCP server, if this build includes it.
    static var localServerURL: URL? {
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "openscribe-mcp"),
           FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        // `swift run` / development builds sit next to the helper in .build.
        let sibling = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("openscribe-mcp")
        return FileManager.default.isExecutableFile(atPath: sibling.path) ? sibling : nil
    }

    static var claudeDesktopConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    }

    /// Adds (or updates) the `openscribe` entry in Claude Desktop's config, keeping everything else
    /// and leaving a backup of the previous file beside it.
    static func installInClaudeDesktop(server: URL) throws {
        let url = claudeDesktopConfigURL
        var config: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let existing = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "Claude Desktop’s config isn’t valid JSON, so it was left unchanged."])
            }
            config = existing
            try data.write(to: url.deletingLastPathComponent().appendingPathComponent("claude_desktop_config.backup.json"), options: .atomic)
        }
        var servers = config["mcpServers"] as? [String: Any] ?? [:]
        servers["openscribe"] = ["command": server.path]
        config["mcpServers"] = servers
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }
}

/// Receives `openscribe://` links. Registered as the GetURL Apple Event handler so it works without
/// a SwiftUI window scene.
private final class URLEventHandler: NSObject {
    var onURL: (@MainActor (URL) -> Void)?

    func install() {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handle(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handle(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: text) else { return }
        MainActor.assumeIsolated { onURL?(url) }
    }
}
