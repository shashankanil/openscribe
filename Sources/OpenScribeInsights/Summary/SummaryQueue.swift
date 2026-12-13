import Foundation
import OpenScribeContext

extension HarnessAvailability {
    /// The exact wording agreed for each case. Shown by `AISummaryStatusBanner` in the app.
    public var userMessage: String? { userMessage(agentName: "Claude Code") }
}

extension HarnessAvailability: Codable {
    private enum CodingKeys: String, CodingKey { case state, detail }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .state) {
        case "ready": self = .ready
        case "notInstalled": self = .notInstalled
        case "notSignedIn": self = .notSignedIn
        default: self = .unreachable(detail: try container.decodeIfPresent(String.self, forKey: .detail) ?? "")
        }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ready: try container.encode("ready", forKey: .state)
        case .notInstalled: try container.encode("notInstalled", forKey: .state)
        case .notSignedIn: try container.encode("notSignedIn", forKey: .state)
        case .unreachable(let detail): try container.encode("unreachable", forKey: .state); try container.encode(detail, forKey: .detail)
        }
    }
}

/// Backoff for connection failures: 30 s, 2 min, 10 min, 30 min, then hourly. After `maxAutomaticAttempts`
/// automatic retries stop; the meeting stays queued and is retried on app activation, wake or Retry.
public struct RetryPolicy: Equatable, Sendable {
    public var delays: [TimeInterval]
    public var maxAutomaticAttempts: Int
    public init(delays: [TimeInterval] = [30, 120, 600, 1800, 3600], maxAutomaticAttempts: Int = 5) {
        self.delays = delays
        self.maxAutomaticAttempts = maxAutomaticAttempts
    }
    /// Delay before the next try after `attempts` failures, or nil when automatic retries are over.
    public func delay(afterFailures attempts: Int) -> TimeInterval? {
        guard attempts >= 1, attempts < maxAutomaticAttempts else { return nil }
        return delays[min(attempts - 1, delays.count - 1)]
    }
}

public struct AISummaryState: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case queued, running, done
        /// Claude Code is unavailable; the meeting waits (see `availability`).
        case waiting
        /// The agent answered but its reply couldn't be used, even after a repair turn.
        case failed
    }
    public var phase: Phase
    public var availability: HarnessAvailability?
    public var attempts: Int
    public var nextAttempt: Date?
    public var lastError: String?
    public var updatedAt: Date
    public init(phase: Phase, availability: HarnessAvailability? = nil, attempts: Int = 0, nextAttempt: Date? = nil, lastError: String? = nil, updatedAt: Date = Date()) {
        self.phase = phase; self.availability = availability; self.attempts = attempts; self.nextAttempt = nextAttempt; self.lastError = lastError; self.updatedAt = updatedAt
    }
    public var message: String? { phase == .waiting ? availability?.userMessage : nil }
}

/// Persisted queue of meetings waiting for an AI summary. Survives restarts, so nothing is skipped silently.
public final class SummaryQueueStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    public init(root: URL) { url = root.appendingPathComponent("MeetingMemory", isDirectory: true).appendingPathComponent("summary-queue.json") }

    public func all() -> [String: AISummaryState] {
        lock.lock(); defer { lock.unlock() }
        return read()
    }

    public func state(_ meetingID: String) -> AISummaryState? { all()[meetingID] }

    public func set(_ meetingID: String, _ state: AISummaryState?) throws {
        lock.lock(); defer { lock.unlock() }
        var states = read()
        states[meetingID] = state
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(states).write(to: url, options: .atomic)
    }

    /// Meetings that should be attempted now, oldest first.
    public func due(now: Date = Date(), includeWaitingForUser: Bool) -> [String] {
        all().filter { _, state in
            switch state.phase {
            case .queued: return true
            case .running: return true // interrupted by a quit or crash
            case .waiting:
                if let next = state.nextAttempt { return next <= now }
                return includeWaitingForUser
            case .done, .failed: return false
            }
        }.sorted { $0.value.updatedAt < $1.value.updatedAt }.map(\.key)
    }

    private func read() -> [String: AISummaryState] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: AISummaryState].self, from: data)) ?? [:]
    }
}

/// Inputs the app prepares for one meeting (transcript already diarized, tagged and redacted).
public struct SummaryJobInput: Sendable {
    public var meetingID: String
    public var workspace: InsightsWorkspace
    public var transcript: InsightsTranscript
    public var context: InsightsContext
    public var redactions: [String: String]
    public var invitees: [Invitee]
    public var mcpServers: [MCPServerSpec]
    /// Session config choices from Settings, e.g. `["model": "haiku", "thought_level": "low"]`.
    public var preferences: [String: String]
    public init(meetingID: String, workspace: InsightsWorkspace, transcript: InsightsTranscript, context: InsightsContext,
                redactions: [String: String] = [:], invitees: [Invitee] = [], mcpServers: [MCPServerSpec] = [], preferences: [String: String] = [:]) {
        self.meetingID = meetingID; self.workspace = workspace; self.transcript = transcript; self.context = context
        self.redactions = redactions; self.invitees = invitees; self.mcpServers = mcpServers; self.preferences = preferences
    }
}

/// Runs queued meetings through a harness. Recording, transcription and the basic summary never depend on it.
public actor SummaryCoordinator {
    public typealias InputProvider = @Sendable (_ meetingID: String) async throws -> SummaryJobInput?
    public typealias Completion = @Sendable (_ meetingID: String, _ insights: MeetingInsights) async throws -> Void
    public typealias StateObserver = @Sendable (_ meetingID: String, _ state: AISummaryState?) -> Void

    private var harness: any Harness
    private let queue: SummaryQueueStore
    private let retry: RetryPolicy
    private let now: @Sendable () -> Date
    private let input: InputProvider
    private let completion: Completion
    private var observer: StateObserver?
    private var running = false
    private var rerun = false
    private var rerunIncludesWaiting = false
    private var current: (any HarnessSession)?
    private var currentID: String?
    public private(set) var availability: HarnessAvailability?
    /// Models, effort and other choices the agent reported at the last probe, for the Settings pickers.
    public private(set) var agentOptions: [AgentConfigOption] = []

    public init(harness: any Harness, queue: SummaryQueueStore, retry: RetryPolicy = RetryPolicy(), now: @escaping @Sendable () -> Date = Date.init,
                input: @escaping InputProvider, completion: @escaping Completion) {
        self.harness = harness
        self.queue = queue
        self.retry = retry
        self.now = now
        self.input = input
        self.completion = completion
    }

    public func observe(_ observer: @escaping StateObserver) { self.observer = observer }

    /// Switches agent (Settings → AI agent). Takes effect from the next session; a running one finishes.
    public func setHarness(_ harness: any Harness) {
        self.harness = harness
        availability = nil
        agentOptions = []
    }

    public var harnessName: String { harness.displayName }

    /// Probes now (for Settings: status line and model list) without touching the queue.
    @discardableResult
    public func refreshAgent() async -> HarnessProbe {
        let probe = await harness.probeDetails()
        availability = probe.availability
        if !probe.options.isEmpty || !probe.availability.isReady { agentOptions = probe.options }
        return probe
    }

    public func enqueue(_ meetingID: String) {
        set(meetingID, AISummaryState(phase: .queued, updatedAt: now()))
    }

    /// Drops the meeting from the queue and stops its run. `clearing` also deletes the files a run writes
    /// (transcript, context, redactions, insights). That happens here on the actor, before any await, so a
    /// run already under way can't write them back: every write it makes first checks it is still running.
    /// Other files in the workspace (voices, speaker names) are kept.
    public func remove(_ meetingID: String, clearing workspace: InsightsWorkspace? = nil) async throws {
        set(meetingID, nil)
        var failure: Error?
        if let workspace {
            for url in Self.generatedFiles(in: workspace) where FileManager.default.fileExists(atPath: url.path) {
                do { try FileManager.default.removeItem(at: url) } catch { failure = failure ?? error }
            }
        }
        if currentID == meetingID, let current { await current.cancel() }
        if let failure { throw failure }
    }

    /// The files a run writes from the transcript. Voices and speaker names are not among them.
    public nonisolated static func generatedFiles(in workspace: InsightsWorkspace) -> [URL] {
        [workspace.transcriptJSON, workspace.transcriptMarkdown, workspace.contextJSON, workspace.redactionMap, workspace.insightsJSON]
    }

    /// The Retry button and "Check again": try waiting meetings now, whatever their backoff says.
    public func retryNow() async {
        for id in queue.due(now: .distantFuture, includeWaitingForUser: true) {
            if var state = queue.state(id), state.phase == .waiting { state.nextAttempt = nil; state.attempts = 0; set(id, state) }
        }
        await processDue(includeWaitingForUser: true)
    }

    /// Called on launch, app activation, wake and timer ticks. Meetings waiting on the user (install or
    /// sign-in) are re-checked only when `includeWaitingForUser` is true, so polling stays cheap.
    public func processDue(includeWaitingForUser: Bool = false) async {
        // A call that arrives mid-run (a meeting finished while another was being summarized) is not
        // dropped: the running pass goes round again once it's done.
        guard !running else {
            rerun = true
            rerunIncludesWaiting = rerunIncludesWaiting || includeWaitingForUser
            return
        }
        running = true
        defer { running = false }
        var includeWaiting = includeWaitingForUser
        while true {
            rerun = false
            rerunIncludesWaiting = false
            await processPass(includeWaitingForUser: includeWaiting)
            guard rerun else { return }
            includeWaiting = rerunIncludesWaiting
        }
    }

    private func processPass(includeWaitingForUser: Bool) async {
        let due = queue.due(now: now(), includeWaitingForUser: includeWaitingForUser)
        guard !due.isEmpty else { return }
        // Classify once before starting any session.
        let probe = await harness.probeDetails()
        let found = probe.availability
        availability = found
        if !probe.options.isEmpty { agentOptions = probe.options }
        guard found.isReady else {
            for id in due { markUnavailable(id, found) }
            return
        }
        for id in due {
            if let blocked = await run(id) {
                // Claude Code went away partway through: remaining meetings wait for the same reason.
                for other in due.drop(while: { $0 != id }).dropFirst() { markUnavailable(other, blocked) }
                return
            }
        }
    }

    public func cancelCurrent() async {
        await current?.cancel()
        await current?.close()
        current = nil
    }

    /// The time of the earliest scheduled retry, for the app's timer.
    public func nextWake() -> Date? { queue.all().values.compactMap { $0.phase == .waiting ? $0.nextAttempt : nil }.min() }

    // MARK: - One meeting

    /// The availability problem that stopped this meeting, or nil when it finished (done, or failed for
    /// a reason unrelated to availability).
    private func run(_ id: String) async -> HarnessAvailability? {
        guard let previous = queue.state(id) else { return nil }
        currentID = id
        defer { currentID = nil }
        set(id, AISummaryState(phase: .running, attempts: previous.attempts, updatedAt: now()))
        let job: SummaryJobInput
        do {
            let input = try await input(id)
            guard queue.state(id)?.phase == .running else { return nil }
            guard let prepared = input else { set(id, nil); return nil }
            job = prepared
            try job.workspace.prepare(transcript: job.transcript, context: job.context, redactions: job.redactions)
        } catch {
            guard queue.state(id)?.phase == .running else { return nil }
            set(id, AISummaryState(phase: .failed, attempts: previous.attempts, lastError: error.localizedDescription, updatedAt: now()))
            return nil
        }
        do {
            let session = try await harness.startSession(HarnessSessionConfig(workspace: job.workspace.directory, mcpServers: job.mcpServers,
                                                                              policy: job.workspace.policy, preferences: job.preferences))
            guard queue.state(id)?.phase == .running else { await session.close(); return nil }
            current = session
            defer { current = nil }
            let blocks = InsightsPrompt.blocks(workspace: job.workspace, context: job.context, evidenceToolsAvailable: !job.mcpServers.isEmpty)
            var reply = try await session.complete(blocks)
            guard queue.state(id)?.phase == .running else { await session.close(); return nil }
            var insights: MeetingInsights
            do {
                insights = try MeetingInsights.parse(reply.text, transcript: job.transcript)
            } catch {
                reply = try await session.complete(InsightsPrompt.repair(error: error))
                insights = try MeetingInsights.parse(reply.text, transcript: job.transcript)
            }
            await session.close()
            guard queue.state(id)?.phase == .running else { return nil }
            // Record which model wrote it, e.g. "Claude Code · Haiku 5.5".
            let model = AgentConfigOption.model(in: session.configOptions).flatMap { option in
                option.choices.first { $0.value == option.currentValue }.map { $0.value == "default" ? ($0.description ?? $0.name) : $0.name }
            }
            insights = Self.finalize(insights, job: job, harness: [harness.displayName, model].compactMap { $0 }.joined(separator: " · "), now: now())
            try job.workspace.save(insights)
            try await completion(id, insights)
            guard queue.state(id)?.phase == .running else { return nil }
            set(id, AISummaryState(phase: .done, updatedAt: now()))
            availability = .ready
            return nil
        } catch let error as InsightsParseError {
            guard queue.state(id)?.phase == .running else { return nil }
            set(id, AISummaryState(phase: .failed, attempts: previous.attempts + 1, lastError: error.localizedDescription, updatedAt: now()))
            return nil
        } catch {
            guard queue.state(id)?.phase == .running else { return nil }
            // Detect the case again after a failure partway through: a dropped connection can really be
            // an expired sign-in or an uninstalled agent.
            var found = await harness.classify(error)
            if case .unreachable = found {
                let probed = await harness.probe()
                if probed == .notInstalled || probed == .notSignedIn { found = probed }
            }
            availability = found
            markUnavailable(id, found, lastError: String(describing: error))
            return found
        }
    }

    private func markUnavailable(_ id: String, _ found: HarnessAvailability, lastError: String? = nil) {
        guard let state = queue.state(id) else { return }
        let attempts = state.attempts + (found.retriesAutomatically ? 1 : 0)
        let delay = found.retriesAutomatically ? retry.delay(afterFailures: attempts) : nil
        set(id, AISummaryState(phase: .waiting, availability: found, attempts: attempts, nextAttempt: delay.map { now().addingTimeInterval($0) },
                               lastError: lastError, updatedAt: now()))
    }

    private func set(_ id: String, _ state: AISummaryState?) {
        try? queue.set(id, state)
        observer?(id, state)
    }

    /// Local facts override the model: talk time is measured, attendance is matched against the invite,
    /// known speaker names win, and redacted values are restored for display on this Mac.
    static func finalize(_ raw: MeetingInsights, job: SummaryJobInput, harness: String, now: Date) -> MeetingInsights {
        var insights = Redaction.restore(raw, replacements: job.redactions)
        var names: [String: String] = [:]
        for speaker in insights.speakers where speaker.confidence >= 0.6 { if let name = speaker.name { names[speaker.speakerId] = name } }
        for profile in job.context.speakers {
            if let known = profile.knownName { names[profile.id] = known }
            else if profile.isUser, let user = job.context.userName { names[profile.id] = user }
        }
        insights.talkTime = TalkTimeCalculator.compute(job.transcript, names: names)
        insights.talkTimeIsEstimated = job.transcript.turns.isEmpty
        if !job.invitees.isEmpty {
            insights.attendees = AttendanceMatcher.reconcile(invitees: job.invitees, speakerNames: names, talk: insights.talkTime)
        }
        if insights.language.others.isEmpty && insights.language.primary == "en" {
            let measured = LanguageTagger.summary(job.transcript)
            if measured.primary != "en" || !measured.others.isEmpty { insights.language = measured }
        }
        insights.generatedBy = harness
        insights.generatedAt = now
        return insights
    }
}

enum Redaction {
    /// Restores every redacted placeholder in every string of the insights.
    static func restore(_ insights: MeetingInsights, replacements: [String: String]) -> MeetingInsights {
        guard !replacements.isEmpty, let value = try? JSONValue.encoding(insights) else { return insights }
        func walk(_ value: JSONValue) -> JSONValue {
            switch value {
            case .string(let text): return .string(Redactor.restore(text, replacements: replacements))
            case .array(let items): return .array(items.map(walk))
            case .object(let object): return .object(object.mapValues(walk))
            default: return value
            }
        }
        let decoder = JSONDecoder()
        guard let data = try? JSONEncoder().encode(walk(value)), let restored = try? decoder.decode(MeetingInsights.self, from: data) else { return insights }
        return restored
    }
}
