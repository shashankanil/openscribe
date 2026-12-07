import Foundation
import OpenScribeContext
import XCTest
@testable import OpenScribeInsights

/// Runs the real Claude Code ACP adapter end to end. Skipped unless OPENSCRIBE_LIVE_ACP=1, because it
/// needs `claude-agent-acp` installed and a logged-in Claude account, and it spends tokens.
final class LiveClaudeCodeTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPENSCRIBE_LIVE_ACP"] == "1", "set OPENSCRIBE_LIVE_ACP=1 to run")
    }

    /// The environment a Finder-launched app gets: no shell PATH.
    private var guiLocator: AgentLocator {
        AgentLocator(environment: ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "USER": NSUserName()])
    }

    func testProbeIsReady() async {
        let probe = await ClaudeCodeHarness.harness(locator: guiLocator).probeDetails()
        XCTAssertEqual(probe.availability, .ready)
        XCTAssertFalse(probe.options.isEmpty)
    }

    /// The Settings "Set up" button: installs the adapter into OpenScribe's own folder, then Claude Code is ready from there.
    func testOneClickSetupInstallsAWorkingAdapter() async throws {
        let directory = temporaryDirectory("live-install").appendingPathComponent("Agents")
        let installer = AgentInstaller(locator: guiLocator, directory: directory)
        try await installer.install(package: ClaudeCodeHarness.npmPackage, executable: ClaudeCodeHarness.agentExecutable)
        let definition = ClaudeCodeHarness.definition(locator: guiLocator, managedBinDirectory: installer.binDirectory.path)
        XCTAssertEqual(definition.locate()?.executable.deletingLastPathComponent().path, installer.binDirectory.path)
        let probe = await ACPHarness(definition).probeDetails()
        XCTAssertEqual(probe.availability, .ready)
    }

    func testSummarizesAMeeting() async throws { try await summarize(mcp: false) }

    /// The app also gives the session the meeting's evidence tools (`openscribe-mcp --evidence`).
    func testSummarizesAMeetingWithEvidenceServer() async throws { try await summarize(mcp: true) }

    private func summarize(mcp: Bool) async throws {
        let root = temporaryDirectory(mcp ? "live-mcp" : "live")
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/openscribe-mcp").path
        if mcp { try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "build openscribe-mcp first") }
        let saved = SummaryCoordinatorTests.Box<[String: MeetingInsights]>([:])
        let queue = SummaryQueueStore(root: root)
        let coordinator = SummaryCoordinator(harness: ClaudeCodeHarness.harness(locator: guiLocator), queue: queue, input: { id in
            SummaryJobInput(meetingID: id, workspace: InsightsWorkspace(meetingDirectory: root.appendingPathComponent(id)), transcript: sampleTranscript(),
                            context: InsightsContext(meetingTitle: "Sync", meetingDate: Date(), userName: "Shashank",
                                                     speakers: [SpeakerProfile(id: "M1", track: "microphone", isUser: true)]),
                            redactions: [:],
                            mcpServers: mcp ? [MCPServerSpec(name: EvidenceServer.serverName, command: binary,
                                                             arguments: ["--evidence", root.appendingPathComponent(id).path],
                                                             environment: ["OPENSCRIBE_DATA_DIR": root.path, "OPENSCRIBE_REDACT": "1", "OPENSCRIBE_REDACT_TERMS": ""])] : [])
        }, completion: { id, insights in saved.value[id] = insights })
        await coordinator.enqueue("live")
        await coordinator.processDue()
        let state = queue.state("live")
        XCTAssertEqual(state?.phase, .done, "state: \(String(describing: state))")
        XCTAssertNotNil(saved.value["live"])
    }
}
