import Foundation
import OpenScribeInsights

/// Maintenance modes for meeting intelligence, like `--update-smoke`: they run the app's own code inside
/// the real bundle (same signature, same Finder-style environment), print result lines, and exit.
///
///   OpenScribe --agent-smoke                 the Settings → Meetings & AI check
///   OpenScribe --summary-smoke <meeting-id>  summarizes a copy of a saved meeting in a scratch profile,
///                                            through the full pipeline (diarization, redaction, the
///                                            bundled evidence server, Claude Code). The real profile is
///                                            only read.
@MainActor
enum IntelligenceSmoke {
    static func run(arguments: [String]) async -> Int32 {
        if arguments.contains("--agent-smoke") { return await agent() }
        if let index = arguments.firstIndex(of: "--summary-smoke") {
            guard arguments.indices.contains(index + 1), let id = UUID(uuidString: arguments[index + 1]) else {
                say("summary-smoke usage: --summary-smoke <meeting-id>")
                return 2
            }
            return await summary(id)
        }
        return 2
    }

    private static func say(_ line: String) { print(line); fflush(stdout) }

    private static func agent() async -> Int32 {
        let config = AppStore().settings.intelligence
        let harness = AgentRegistry.harness(id: config.agentID, custom: config.customAgent,
                                            managedBinDirectory: AppPaths.root.appendingPathComponent("Agents/node_modules/.bin").path)
        say("agent-smoke agent=\(harness.displayName) PATH=\(ProcessInfo.processInfo.environment["PATH"] ?? "-")")
        guard let spec = harness.definition.locate() else {
            say("agent-smoke located=none")
            return 1
        }
        say("agent-smoke located=\(spec.executable.path) childPATH=\(spec.environment["PATH"] ?? "-")")
        let probe = await harness.probeDetails()
        say("agent-smoke availability=\(probe.availability) options=\(probe.options.map(\.id))")
        guard !probe.availability.isReady else { return 0 }
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-agent-smoke-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        do {
            let session = try await harness.startSession(HarnessSessionConfig(workspace: workspace, policy: PermissionPolicy(readableRoots: [workspace])))
            await session.close()
            say("agent-smoke retry=ok")
        } catch {
            say("agent-smoke error=\(String(describing: error))")
        }
        return 1
    }

    private static func summary(_ id: UUID) async -> Int32 {
        let fm = FileManager.default
        let source = AppPaths.root.appendingPathComponent("Meetings").appendingPathComponent(id.uuidString)
        guard fm.fileExists(atPath: source.path) else {
            say("summary-smoke no meeting \(id.uuidString) in \(AppPaths.root.path)")
            return 2
        }
        let scratch = fm.temporaryDirectory.appendingPathComponent("openscribe-summary-smoke-\(UUID().uuidString)", isDirectory: true)
        let meetingCopy = scratch.appendingPathComponent("Meetings").appendingPathComponent(id.uuidString)
        do {
            try fm.createDirectory(at: meetingCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: meetingCopy)
            try? fm.removeItem(at: meetingCopy.appendingPathComponent("ai"))
        } catch {
            say("summary-smoke copy failed: \(error.localizedDescription)")
            return 1
        }
        defer { try? fm.removeItem(at: scratch) }
        let settings = AppStore().settings
        let meetings = MeetingController(store: MeetingStore(root: scratch.appendingPathComponent("Meetings")), credentialRootURL: scratch)
        guard meetings.store.record(id) != nil else {
            say("summary-smoke the copied meeting could not be loaded")
            return 1
        }
        let intelligence = MeetingIntelligence(root: scratch, meetings: meetings, settings: { settings })
        let queue = SummaryQueueStore(root: scratch)
        let start = Date()
        say("summary-smoke start meeting=\(id.uuidString) agent=\(intelligence.agentName)")
        intelligence.summarize(id)
        var last = ""
        while Date().timeIntervalSince(start) < 600 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let state = queue.state(id.uuidString)
            let line = state.map { "\($0.phase.rawValue) availability=\($0.availability.map { "\($0)" } ?? "-") error=\($0.lastError ?? "-")" } ?? "none"
            if line != last {
                say(String(format: "summary-smoke %.0fs state=%@", Date().timeIntervalSince(start), line))
                last = line
            }
            guard let state else { continue }
            if state.phase == .done {
                let insights = intelligence.workspace(for: id).loadInsights()
                say("summary-smoke done topics=\(insights?.topics.count ?? -1) actions=\(insights?.actionItems.count ?? -1)")
                return insights == nil ? 1 : 0
            }
            if state.phase == .failed || state.phase == .waiting { return 1 }
        }
        say("summary-smoke timed out")
        return 1
    }
}
