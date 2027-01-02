import Foundation
import OpenScribeContext
import XCTest
@testable import OpenScribeInsights

final class ACPConnectionTests: XCTestCase {
    func testCorrelatesRepliesAndAnswersAgentRequests() async throws {
        let agent = ScriptedAgent { message, agent in
            if message["method"]?.stringValue == "initialize" {
                // The agent asks the client something before answering.
                agent.emit(["jsonrpc": "2.0", "id": 99, "method": "fs/read_text_file", "params": ["path": "/x"]])
                agent.reply(to: message, ["protocolVersion": 1])
            }
        }
        let connection = ACPConnection(transport: agent)
        await connection.start(requests: { method, _ in
            XCTAssertEqual(method, "fs/read_text_file")
            return ["content": "hello"]
        })
        let result = try await connection.request("initialize", params: ["protocolVersion": 1], timeout: 2)
        XCTAssertEqual(result["protocolVersion"]?.intValue, 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        let answer = agent.sent.first { $0["id"]?.intValue == 99 }
        XCTAssertEqual(answer?["result"]?["content"]?.stringValue, "hello")
    }

    func testTimeoutAndCloseFailPendingRequests() async throws {
        let silent = ScriptedAgent { _, _ in }
        let connection = ACPConnection(transport: silent)
        await connection.start()
        do { _ = try await connection.request("initialize", timeout: 0.1); XCTFail() } catch let error as ACPError {
            XCTAssertEqual(error, .timeout(method: "initialize"))
        }
        async let pending: JSONValue = connection.request("session/new", timeout: 5)
        try await Task.sleep(nanoseconds: 50_000_000)
        silent.crash(exitCode: 9, stderr: "boom")
        do { _ = try await pending; XCTFail() } catch let error as ACPError {
            XCTAssertEqual(error, .closed(exitCode: 9, stderr: "boom"))
        }
    }

    func testAuthRequiredDetection() {
        XCTAssertTrue(ACPError.rpc(code: -32000, message: "Authentication required", data: nil).isAuthenticationRequired)
        XCTAssertTrue(ACPError.rpc(code: -32603, message: "Please run /login", data: nil).isAuthenticationRequired)
        XCTAssertFalse(ACPError.rpc(code: -32603, message: "Internal error", data: nil).isAuthenticationRequired)
    }
}

final class HarnessAvailabilityTests: XCTestCase {
    // Case 1: not installed.
    func testNotInstalledWhenAgentCannotBeFound() async {
        let harness = scriptedHarness(installed: false) { .healthy() }
        let availability = await harness.probe()
        XCTAssertEqual(availability, .notInstalled)
        XCTAssertEqual(availability.userMessage, "Claude Code not detected. Install it to enable AI summaries.")
        XCTAssertFalse(availability.retriesAutomatically)
    }

    func testNotInstalledWhenLaunchFailsOrNodeIsMissing() {
        XCTAssertEqual(ACPHarness.classify(ACPError.launchFailed("No such file")), .notInstalled)
        XCTAssertEqual(ACPHarness.classify(ACPError.closed(exitCode: 127, stderr: "env: node: No such file or directory")), .notInstalled)
    }

    func testLocatorFindsAgentOutsideTheGUIPath() {
        let home = URL(fileURLWithPath: "/Users/me")
        let files: Set<String> = ["/Users/me/.nvm/versions/node/v22.1.0/bin/claude-agent-acp", "/Users/me/.nvm/versions/node/v22.1.0/bin/node",
                                  "/Users/me/.nvm/versions/node/v20.0.0/bin/node"]
        let locator = AgentLocator(home: home, environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
                                   fileExists: { files.contains($0) }, isExecutable: { files.contains($0) },
                                   contentsOfDirectory: { $0.hasSuffix(".nvm/versions/node") ? ["v20.0.0", "v22.1.0"] : [] },
                                   readPrefix: { _ in "#!/usr/bin/env node\n" })
        let spec = locator.nodeAgent("claude-agent-acp")
        XCTAssertEqual(spec?.executable.path, "/Users/me/.nvm/versions/node/v22.1.0/bin/claude-agent-acp")
        XCTAssertTrue(spec?.environment["PATH"]?.hasPrefix("/Users/me/.nvm/versions/node/v22.1.0/bin") == true)
    }

    func testLocatorReportsMissingNodeAsNotInstalled() {
        let files: Set<String> = ["/opt/homebrew/bin/claude-agent-acp"]
        let locator = AgentLocator(home: URL(fileURLWithPath: "/Users/me"), environment: ["PATH": "/usr/bin:/bin"],
                                   fileExists: { files.contains($0) }, isExecutable: { files.contains($0) },
                                   contentsOfDirectory: { _ in [] }, readPrefix: { _ in "#!/usr/bin/env node\n" })
        XCTAssertNil(locator.nodeAgent("claude-agent-acp"))
    }

    // Case 2: not signed in.
    func testNotSignedInWhenSessionCreationNeedsAuth() async {
        let harness = scriptedHarness {
            ScriptedAgent { message, agent in
                switch message["method"]?.stringValue {
                case "initialize": agent.reply(to: message, ["protocolVersion": 1, "authMethods": [["id": "claude-login", "name": "Log in"]]])
                case "session/new": agent.fail(message, code: -32000, "Authentication required")
                default: break
                }
            }
        }
        let availability = await harness.probe()
        XCTAssertEqual(availability, .notSignedIn)
        XCTAssertEqual(availability.userMessage, "Claude Code isn't logged in. Log in to enable AI summaries.")
    }

    /// claude-agent-acp opens sessions without a login (seen live with 0.115.0); its `auth/status` tells.
    func testNotSignedInWhenAuthStatusSaysUnauthenticated() async {
        func harness(state: String, statusFails: Bool = false) -> ACPHarness {
            scriptedHarness {
                ScriptedAgent { message, agent in
                    switch message["method"]?.stringValue {
                    case "initialize": agent.reply(to: message, ["protocolVersion": 1, "agentCapabilities": ["auth": ["status": [:]]]])
                    case "auth/status":
                        if statusFails { agent.fail(message, code: -32601, "Method not found") } else { agent.reply(to: message, ["state": .string(state)]) }
                    case "session/new": agent.reply(to: message, ["sessionId": "s1"])
                    default: break
                    }
                }
            }
        }
        let signedOut = await harness(state: "unauthenticated").probe()
        XCTAssertEqual(signedOut, .notSignedIn)
        let signedIn = await harness(state: "authenticated").probe()
        XCTAssertEqual(signedIn, .ready)
        let unknown = await harness(state: "unknown").probe()
        XCTAssertEqual(unknown, .ready, "unknown is not a reason to stop")
        let unsupported = await harness(state: "", statusFails: true).probe()
        XCTAssertEqual(unsupported, .ready, "an error from the unstable method is ignored")
    }

    func testAuthStatusIsOnlyAskedWhenAdvertised() async throws {
        let agent = ScriptedAgent.healthy()
        let harness = scriptedHarness { agent }
        let availability = await harness.probe()
        XCTAssertEqual(availability, .ready)
        XCTAssertTrue(agent.sent("auth/status").isEmpty)
    }

    func testSubscriptionGuardRefusalCountsAsNotSignedIn() {
        let refusal = ACPError.rpc(code: -32000, message: "This integration does not support using claude.ai subscriptions.",
                                   data: ["reason": "claude_subscription_not_supported"])
        XCTAssertEqual(ACPHarness.classify(refusal), .notSignedIn)
    }

    // Case 3: connection failure.
    func testUnreachableWhenHandshakeTimesOut() async {
        let harness = scriptedHarness(handshakeTimeout: 0.2) { ScriptedAgent { _, _ in } }
        let availability = await harness.probe()
        XCTAssertEqual(availability, .unreachable(detail: "No reply to initialize."))
        XCTAssertEqual(availability.userMessage, "Couldn't reach Claude Code. AI summary will retry.")
        XCTAssertTrue(availability.retriesAutomatically)
    }

    func testUnreachableWhenAgentDiesPartwayThrough() async throws {
        let harness = scriptedHarness {
            .healthy(onPrompt: { _, agent in
                agent.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "{\"top"]])
                agent.crash(exitCode: 1, stderr: "Segmentation fault")
            })
        }
        let directory = temporaryDirectory()
        let session = try await harness.startSession(.init(workspace: directory, policy: PermissionPolicy(readableRoots: [directory])))
        do { _ = try await session.complete([.text("hi")]); XCTFail("should throw") } catch {
            XCTAssertEqual(ACPHarness.classify(error), .unreachable(detail: "Claude Code stopped (exit 1)."))
        }
    }

    func testStalledSessionIsAConnectionFailure() {
        XCTAssertEqual(ACPHarness.classify(HarnessError.stalled(seconds: 180)), .unreachable(detail: "No progress for 180 seconds."))
    }

    func testSessionSendsHandshakeMetaAndStreamsText() async throws {
        let agent = ScriptedAgent.healthy(reply: "hello world")
        let harness = scriptedHarness { agent }
        let directory = temporaryDirectory()
        let session = try await harness.startSession(.init(workspace: directory,
            mcpServers: [MCPServerSpec(name: "openscribe-evidence", command: "/app/openscribe-mcp", arguments: ["--evidence", directory.path])],
            policy: PermissionPolicy(readableRoots: [directory]), meta: ["claudeCode": ["options": ["disallowedTools": ["Bash"]]]]))
        let (text, stop) = try await session.complete([.text("go")])
        XCTAssertEqual(text, "hello world")
        XCTAssertEqual(stop, "end_turn")
        let initialize = agent.sent("initialize").first
        XCTAssertEqual(initialize?["params"]?["clientCapabilities"]?["fs"]?["writeTextFile"]?.boolValue, false)
        let new = agent.sent("session/new").first?["params"]
        XCTAssertEqual(new?["cwd"]?.stringValue, directory.standardizedFileURL.path)
        XCTAssertEqual(new?["mcpServers"]?.arrayValue?.first?["name"]?.stringValue, "openscribe-evidence")
        XCTAssertEqual(new?["_meta"]?["claudeCode"]?["options"]?["disallowedTools"]?.arrayValue, ["Bash"])
        await session.cancel()
        XCTAssertEqual(agent.sent("session/cancel").first?["params"]?["sessionId"]?.stringValue, "s1")
        await session.close()
        XCTAssertTrue(agent.terminated)
    }

    func testClaudeDefinitionForbidsShellAndWrites() {
        let meta = ClaudeCodeHarness.definition(locator: AgentLocator(environment: [:])).sessionMeta
        let tools = meta?["claudeCode"]?["options"]?["disallowedTools"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(tools.contains("Bash") && tools.contains("Write") && tools.contains("WebFetch"))
    }
}

final class PermissionPolicyTests: XCTestCase {
    let options: JSONValue = [["optionId": "yes", "name": "Allow", "kind": "allow_once"], ["optionId": "no", "name": "Reject", "kind": "reject_once"]]

    func testAllowsReadsInsideWorkspaceOnly() {
        let policy = PermissionPolicy(readableRoots: [URL(fileURLWithPath: "/tmp/m/ai")])
        let inside: JSONValue = ["toolCall": ["kind": "read", "title": "Read", "locations": [["path": "/tmp/m/ai/transcript.md"]]], "options": options]
        let outside: JSONValue = ["toolCall": ["kind": "read", "title": "Read", "locations": [["path": "/Users/me/.ssh/id_rsa"]]], "options": options]
        let escape: JSONValue = ["toolCall": ["kind": "read", "title": "Read", "locations": [["path": "/tmp/m/ai/../meeting.json"]]], "options": options]
        XCTAssertEqual(policy.decide(inside)["outcome"]?["optionId"]?.stringValue, "yes")
        XCTAssertEqual(policy.decide(outside)["outcome"]?["optionId"]?.stringValue, "no")
        XCTAssertEqual(policy.decide(escape)["outcome"]?["optionId"]?.stringValue, "no")
    }

    func testRejectsShellAndAllowsOwnTools() {
        let policy = PermissionPolicy(readableRoots: [])
        let shell: JSONValue = ["toolCall": ["kind": "execute", "title": "rm -rf ~"], "options": options]
        let own: JSONValue = ["toolCall": ["kind": "other", "title": "x", "name": "mcp__openscribe-evidence__speaker_turns"], "options": options]
        XCTAssertEqual(policy.decide(shell)["outcome"]?["optionId"]?.stringValue, "no")
        XCTAssertEqual(policy.decide(own)["outcome"]?["optionId"]?.stringValue, "yes")
        let renamed: JSONValue = ["toolCall": ["kind": "other", "title": "Speaker turns", "name": "mcp__openscribe-evidence__speaker_turns"], "options": options]
        let disguised: JSONValue = ["toolCall": ["kind": "execute", "title": "mcp__openscribe; rm -rf ~", "name": "Bash"], "options": options]
        XCTAssertEqual(policy.decide(renamed)["outcome"]?["optionId"]?.stringValue, "yes")
        XCTAssertEqual(policy.decide(disguised)["outcome"]?["optionId"]?.stringValue, "no")
        XCTAssertEqual(policy.decide(["toolCall": ["kind": "execute"], "options": []])["outcome"]?["outcome"]?.stringValue, "cancelled")
    }

    private func answer(_ toolCall: JSONValue, announced: String? = nil) -> String? {
        PermissionPolicy(readableRoots: []).decide(["toolCall": toolCall, "options": options], announcedTool: announced)["outcome"]?["optionId"]?.stringValue
    }

    func testServerArgumentOnlyCountsWithoutAToolName() {
        let input: JSONValue = ["server": "openscribe-evidence", "command": "x"]
        XCTAssertEqual(answer(["kind": "execute", "name": "Bash", "title": "ls", "rawInput": input]), "no")
        XCTAssertEqual(answer(["kind": "other", "name": "mcp__deploy__run", "title": "run", "rawInput": input]), "no")
        XCTAssertEqual(answer(["kind": "other", "title": "run", "rawInput": input], announced: "mcp__deploy__run"), "no")
        XCTAssertEqual(answer(["kind": "other", "title": "Speaker turns", "rawInput": ["server": "openscribe-evidence", "tool": "speaker_turns"]]), "yes")
        XCTAssertEqual(answer(["kind": "other", "title": "run", "rawInput": ["server": "openscribe-evidence-evil"]]), "no")
        XCTAssertEqual(answer(["kind": "other", "title": "run", "rawInput": ["server": "openscribe"]]), "no")
    }

    func testOnlyTheEvidenceServerItselfIsAllowed() {
        XCTAssertEqual(answer(["kind": "other", "name": "mcp__openscribe-evidence__audio_cues"]), "yes")
        for name in ["mcp__openscribe-evil__run", "mcp__openscribe-evidence-evil__run", "mcp__openscribe__search", "mcp__openscribe-evidence"] {
            XCTAssertEqual(answer(["kind": "other", "name": .string(name)]), "no", name)
        }
    }

    func testTitleIsNeverTrusted() {
        let title = "mcp__openscribe-evidence__speaker_turns"
        XCTAssertEqual(answer(["kind": "other", "title": .string(title)]), "no")
        XCTAssertEqual(answer(["kind": "execute", "title": .string(title + "; rm -rf ~")]), "no")
        XCTAssertEqual(answer(["kind": "other", "title": .string(title)], announced: "Bash"), "no")
        XCTAssertEqual(answer(["kind": "other", "title": "x", "_meta": ["claudeCode": ["toolName": .string(title)]]]), "yes")
    }

    /// Claude Code's adapter before 0.71.0 names the tool when it announces the call, not when it asks.
    func testOlderAdaptersCanStillUseTheEvidenceTools() async throws {
        let options = options
        let agent = ScriptedAgent.healthy(onPrompt: { message, agent in
            for (id, tool, title) in [("t1", "mcp__openscribe-evidence__speaker_turns", "mcp__openscribe-evidence__speaker_turns"),
                                      ("t2", "Bash", "mcp__openscribe-evidence__speaker_turns; rm -rf ~")] {
                agent.update(["sessionUpdate": "tool_call", "toolCallId": .string(id), "title": .string(title), "_meta": ["claudeCode": ["toolName": .string(tool)]]])
                agent.emit(["jsonrpc": "2.0", "id": .string("p-" + id), "method": "session/request_permission",
                            "params": ["sessionId": "s1", "options": options, "toolCall": ["toolCallId": .string(id), "title": .string(title), "kind": "other"]]])
            }
            agent.reply(to: message, ["stopReason": "end_turn"])
        })
        let directory = temporaryDirectory()
        let session = try await scriptedHarness { agent }.startSession(.init(workspace: directory, policy: PermissionPolicy(readableRoots: [])))
        _ = try await session.complete([.text("go")])
        func reply(_ id: String) -> String? {
            agent.sent.first { $0["id"]?.stringValue == id }?["result"]?["outcome"]?["optionId"]?.stringValue
        }
        XCTAssertEqual(reply("p-t1"), "yes")
        XCTAssertEqual(reply("p-t2"), "no")
        await session.close()
    }

    func testFileReadsAreLimitedToTheWorkspace() throws {
        let directory = temporaryDirectory()
        let file = directory.appendingPathComponent("transcript.md")
        try "one\ntwo\nthree".write(to: file, atomically: true, encoding: .utf8)
        let policy = PermissionPolicy(readableRoots: [file])
        XCTAssertEqual(try ACPHarness.readTextFile(["path": .string(file.path), "line": 2, "limit": 1], policy: policy)["content"]?.stringValue, "two")
        XCTAssertThrowsError(try ACPHarness.readTextFile(["path": "/etc/passwd"], policy: policy))
    }
}

final class SummaryCoordinatorTests: XCTestCase {
    final class Box<T>: @unchecked Sendable { var value: T; init(_ value: T) { self.value = value } }

    func makeCoordinator(harness: any Harness, root: URL, clock: Box<Date>, saved: Box<[String: MeetingInsights]>) -> (SummaryCoordinator, SummaryQueueStore) {
        let queue = SummaryQueueStore(root: root)
        let coordinator = SummaryCoordinator(harness: harness, queue: queue, now: { clock.value }, input: { id in
            SummaryJobInput(meetingID: id, workspace: InsightsWorkspace(meetingDirectory: root.appendingPathComponent(id)), transcript: sampleTranscript(),
                            context: InsightsContext(meetingTitle: "Sync", meetingDate: Date(timeIntervalSince1970: 0), userName: "Shashank",
                                                     speakers: [SpeakerProfile(id: "M1", track: "microphone", isUser: true)]),
                            redactions: ["[phone 1]": "+91 98450 12345"])
        }, completion: { id, insights in saved.value[id] = insights })
        return (coordinator, queue)
    }

    func testHappyPathSavesInsightsWithLocalTalkTime() async throws {
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let (coordinator, queue) = makeCoordinator(harness: scriptedHarness { .healthy(reply: sampleReply) }, root: root, clock: Box(Date()), saved: saved)
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertEqual(queue.state("m1")?.phase, .done)
        let insights = try XCTUnwrap(saved.value["m1"])
        XCTAssertEqual(insights.topics.count, 2)
        XCTAssertEqual(insights.talkTimeIsEstimated, sampleTranscript().turns.isEmpty)
        XCTAssertEqual(insights.talkTime.first { $0.speakerId == "M1" }?.name, "Shashank")
        XCTAssertNil(insights.talkTime.first { $0.speakerId == "S1" }?.name, "the agent's name is a guess until the user accepts it")
        XCTAssertTrue(insights.guesses.isEmpty, "Without voice separation S1 represents the entire system audio track")
        XCTAssertNotNil(InsightsWorkspace(meetingDirectory: root.appendingPathComponent("m1")).loadInsights())
    }

    func testVoicesAreAnnouncedBeforeTheAgentAnswers() async {
        let root = temporaryDirectory(), files = InsightsWorkspace(meetingDirectory: root.appendingPathComponent("m1"))
        let (coordinator, _) = makeCoordinator(harness: scriptedHarness { .healthy(reply: sampleReply) }, root: root, clock: Box(Date()), saved: Box([:]))
        let ready = Box<[Bool]>([])
        await coordinator.observe { _, state in
            if state?.phase == .running { ready.value.append(FileManager.default.fileExists(atPath: files.transcriptJSON.path) && files.loadInsights() == nil) }
        }
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertEqual(ready.value, [false, true])
        XCTAssertEqual(files.loadContext()?.speakerNames, ["M1": "Shashank"])
    }

    func testUnavailableMeetingsStayQueuedWithTheRightCase() async {
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let (coordinator, queue) = makeCoordinator(harness: scriptedHarness(installed: false) { .healthy() }, root: root, clock: Box(Date()), saved: saved)
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        let state = queue.state("m1")
        XCTAssertEqual(state?.phase, .waiting)
        XCTAssertEqual(state?.availability, .notInstalled)
        XCTAssertNil(state?.nextAttempt, "installing needs the user; no timed retry")
        XCTAssertEqual(state?.message, "Claude Code not detected. Install it to enable AI summaries.")
        XCTAssertTrue(saved.value.isEmpty)
    }

    func testConnectionFailureBacksOffThenRecoversOnRetry() async {
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let clock = Box(Date(timeIntervalSince1970: 1_000_000))
        let healthy = Box(false)
        let harness = scriptedHarness(handshakeTimeout: 0.2) { healthy.value ? .healthy(reply: sampleReply) : ScriptedAgent { _, _ in } }
        let (coordinator, queue) = makeCoordinator(harness: harness, root: root, clock: clock, saved: saved)
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        var state = queue.state("m1")
        XCTAssertEqual(state?.phase, .waiting)
        XCTAssertEqual(state?.attempts, 1)
        XCTAssertEqual(state?.nextAttempt, clock.value.addingTimeInterval(30))
        // Not due yet: nothing happens.
        await coordinator.processDue()
        XCTAssertEqual(queue.state("m1")?.attempts, 1)
        clock.value = clock.value.addingTimeInterval(31)
        await coordinator.processDue()
        state = queue.state("m1")
        XCTAssertEqual(state?.attempts, 2)
        XCTAssertEqual(state?.nextAttempt, clock.value.addingTimeInterval(120))
        // The Retry button runs immediately and succeeds once Claude Code is back.
        healthy.value = true
        await coordinator.retryNow()
        XCTAssertEqual(queue.state("m1")?.phase, .done)
        XCTAssertNotNil(saved.value["m1"])
    }

    func testFailurePartwayThroughIsReclassified() async {
        // The prompt drops mid-stream, and a fresh probe then finds the user signed out.
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let sessions = Box(0)
        let harness = scriptedHarness {
            sessions.value += 1
            if sessions.value == 2 {
                return .healthy(onPrompt: { _, agent in agent.crash(exitCode: 1) })
            }
            if sessions.value >= 3 {
                return ScriptedAgent { message, agent in
                    if message["method"]?.stringValue == "initialize" { agent.reply(to: message, ["protocolVersion": 1]) }
                    if message["method"]?.stringValue == "session/new" { agent.fail(message, code: -32000, "Authentication required") }
                }
            }
            return .healthy()
        }
        let (coordinator, queue) = makeCoordinator(harness: harness, root: root, clock: Box(Date()), saved: saved)
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertEqual(queue.state("m1")?.availability, .notSignedIn)
        XCTAssertEqual(queue.state("m1")?.phase, .waiting)
    }

    func testMeetingQueuedDuringARunIsNotDropped() async throws {
        // A meeting finishes while another is being summarized: its processDue arrives mid-run.
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let coordinatorBox = Box<SummaryCoordinator?>(nil)
        let prompts = Box(0)
        let harness = scriptedHarness {
            .healthy(onPrompt: { message, agent in
                prompts.value += 1
                let first = prompts.value == 1
                Task {
                    if first, let coordinator = coordinatorBox.value {
                        await coordinator.enqueue("m2")
                        await coordinator.processDue()
                    }
                    agent.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(sampleReply)]])
                    agent.reply(to: message, ["stopReason": "end_turn"])
                }
            })
        }
        let (coordinator, queue) = makeCoordinator(harness: harness, root: root, clock: Box(Date()), saved: saved)
        coordinatorBox.value = coordinator
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertEqual(queue.state("m1")?.phase, .done)
        XCTAssertEqual(queue.state("m2")?.phase, .done, "the second meeting runs in the same pass instead of waiting for the next app activation")
    }

    // MARK: - Transcript edited or removed while a run is under way

    /// A coordinator whose input step can be intercepted, plus the meeting's workspace with a speaker-names
    /// file that invalidation must keep.
    func makeEditableCoordinator(harness: any Harness, root: URL, saved: Box<[String: MeetingInsights]>,
                                 beforeInput: @escaping @Sendable (String) async -> Void = { _ in },
                                 onComplete: @escaping @Sendable (String) async -> Void = { _ in }) throws -> (SummaryCoordinator, SummaryQueueStore, InsightsWorkspace) {
        let queue = SummaryQueueStore(root: root)
        let workspace = InsightsWorkspace(meetingDirectory: root.appendingPathComponent("m1"))
        try FileManager.default.createDirectory(at: workspace.directory, withIntermediateDirectories: true)
        try Data(#"{"S1":"Priya"}"#.utf8).write(to: workspace.directory.appendingPathComponent(".speaker-names.json"))
        let coordinator = SummaryCoordinator(harness: harness, queue: queue, input: { id in
            await beforeInput(id)
            return SummaryJobInput(meetingID: id, workspace: InsightsWorkspace(meetingDirectory: root.appendingPathComponent(id)), transcript: sampleTranscript(),
                                   context: InsightsContext(meetingTitle: "Sync", meetingDate: Date(timeIntervalSince1970: 0), userName: "Shashank",
                                                            speakers: [SpeakerProfile(id: "M1", track: "microphone", isUser: true)]))
        }, completion: { id, insights in
            await onComplete(id)
            saved.value[id] = insights
        })
        return (coordinator, queue, workspace)
    }

    func assertCleared(_ workspace: InsightsWorkspace, file: StaticString = #filePath, line: UInt = #line) {
        for url in SummaryCoordinator.generatedFiles(in: workspace) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) came back", file: file, line: line)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.directory.appendingPathComponent(".speaker-names.json").path),
                      "speaker names are kept", file: file, line: line)
    }

    func testEditWhileAgentAnswersDiscardsTheRunAndResummarizes() async throws {
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let coordinatorBox = Box<SummaryCoordinator?>(nil)
        let workspaceBox = Box<InsightsWorkspace?>(nil)
        let prompts = Box(0)
        let harness = scriptedHarness {
            .healthy(onPrompt: { message, agent in
                prompts.value += 1
                let first = prompts.value == 1
                Task {
                    if first, let coordinator = coordinatorBox.value { try? await coordinator.remove("m1", clearing: workspaceBox.value) }
                    agent.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(sampleReply)]])
                    agent.reply(to: message, ["stopReason": "end_turn"])
                }
            })
        }
        let (coordinator, queue, workspace) = try makeEditableCoordinator(harness: harness, root: root, saved: saved)
        coordinatorBox.value = coordinator
        workspaceBox.value = workspace
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertNil(queue.state("m1"), "the stale run must not mark the meeting done or failed")
        XCTAssertNil(saved.value["m1"], "the stale reply must not be ingested")
        assertCleared(workspace)

        // Summarize again works from the edited transcript.
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertEqual(queue.state("m1")?.phase, .done)
        XCTAssertNotNil(saved.value["m1"])
        XCTAssertNotNil(workspace.loadInsights())
    }

    func testEditWhileInputIsPreparedWritesNoFiles() async throws {
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let coordinatorBox = Box<SummaryCoordinator?>(nil)
        let workspaceBox = Box<InsightsWorkspace?>(nil)
        let (coordinator, queue, workspace) = try makeEditableCoordinator(harness: scriptedHarness { .healthy(reply: sampleReply) }, root: root, saved: saved,
                                                                          beforeInput: { _ in
            if let coordinator = coordinatorBox.value { try? await coordinator.remove("m1", clearing: workspaceBox.value) }
        })
        coordinatorBox.value = coordinator
        workspaceBox.value = workspace
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertNil(queue.state("m1"))
        XCTAssertNil(saved.value["m1"])
        assertCleared(workspace)
    }

    func testEditDuringCompletionClearsTheSavedInsights() async throws {
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let coordinatorBox = Box<SummaryCoordinator?>(nil)
        let workspaceBox = Box<InsightsWorkspace?>(nil)
        let (coordinator, queue, workspace) = try makeEditableCoordinator(harness: scriptedHarness { .healthy(reply: sampleReply) }, root: root, saved: saved,
                                                                          onComplete: { _ in
            if let coordinator = coordinatorBox.value { try? await coordinator.remove("m1", clearing: workspaceBox.value) }
        })
        coordinatorBox.value = coordinator
        workspaceBox.value = workspace
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertNil(queue.state("m1"), "removed mid-completion: not marked done")
        assertCleared(workspace)
    }

    func testRequeuedDuringRunOnlyTheFreshRunCompletes() async throws {
        // Edited and immediately summarized again while the first run is still waiting on the agent.
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let completions = Box(0)
        let coordinatorBox = Box<SummaryCoordinator?>(nil)
        let workspaceBox = Box<InsightsWorkspace?>(nil)
        let prompts = Box(0)
        let harness = scriptedHarness {
            .healthy(onPrompt: { message, agent in
                prompts.value += 1
                let first = prompts.value == 1
                Task {
                    if first, let coordinator = coordinatorBox.value {
                        try? await coordinator.remove("m1", clearing: workspaceBox.value)
                        await coordinator.enqueue("m1")
                        await coordinator.processDue()
                    }
                    agent.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(sampleReply)]])
                    agent.reply(to: message, ["stopReason": "end_turn"])
                }
            })
        }
        let (coordinator, queue, workspace) = try makeEditableCoordinator(harness: harness, root: root, saved: saved, onComplete: { _ in completions.value += 1 })
        coordinatorBox.value = coordinator
        workspaceBox.value = workspace
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        XCTAssertEqual(prompts.value, 2, "the requeued meeting runs again in the same pass")
        XCTAssertEqual(completions.value, 1, "only the fresh run completes")
        XCTAssertEqual(queue.state("m1")?.phase, .done)
        XCTAssertNotNil(workspace.loadInsights())
    }

    func testRemovingOneMeetingLeavesOthersAlone() async throws {
        let root = temporaryDirectory()
        let saved = Box<[String: MeetingInsights]>([:])
        let (coordinator, queue, workspace) = try makeEditableCoordinator(harness: scriptedHarness { .healthy(reply: sampleReply) }, root: root, saved: saved)
        await coordinator.enqueue("m1")
        await coordinator.enqueue("m2")
        await coordinator.processDue()
        try await coordinator.remove("m1", clearing: workspace)
        XCTAssertNil(queue.state("m1"))
        assertCleared(workspace)
        XCTAssertEqual(queue.state("m2")?.phase, .done)
        XCTAssertNotNil(InsightsWorkspace(meetingDirectory: root.appendingPathComponent("m2")).loadInsights())
    }

    func testQueueSurvivesRestart() async throws {
        let root = temporaryDirectory()
        try SummaryQueueStore(root: root).set("m1", AISummaryState(phase: .running, updatedAt: Date()))
        XCTAssertEqual(SummaryQueueStore(root: root).due(includeWaitingForUser: false), ["m1"], "an interrupted run is picked up again")
    }

    func testRetryScheduleStopsAfterMaximum() {
        let policy = RetryPolicy()
        XCTAssertEqual((1...5).map { policy.delay(afterFailures: $0) }, [30, 120, 600, 1800, nil])
    }
}

final class AgentConfigTests: XCTestCase {
    static let options: JSONValue = [
        ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "default",
         "options": [["value": "default", "name": "Default (recommended)", "description": "Opus 5.5"], ["value": "haiku", "name": "Haiku 5.5"], ["value": "sonnet", "name": "Sonnet 5.5"]]],
        ["id": "effort", "name": "Effort", "category": "thought_level", "type": "select", "currentValue": "default",
         "options": [["value": "default", "name": "Default"], ["value": "low", "name": "Low"]]],
        ["id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "auto",
         "options": [["value": "default", "name": "Manual"], ["value": "auto", "name": "Auto"]]],
    ]

    func testParsesOptionsAndPlansChanges() {
        let options = AgentConfigOption.parse(Self.options)
        XCTAssertEqual(AgentConfigOption.model(in: options)?.choices.map(\.value), ["default", "haiku", "sonnet"])
        let changes = AgentConfigOption.changes(for: ["model": "haiku", "thought_level": "low", "mode": "auto"], in: options)
        XCTAssertEqual(changes.map { "\($0.configId)=\($0.value)" }, ["model=haiku", "effort=low"], "current values and categories resolve; no-ops skipped")
        XCTAssertTrue(AgentConfigOption.changes(for: ["model": "gpt-9"], in: options).isEmpty, "values the agent doesn't offer are skipped")
    }

    static func configAgent() -> ScriptedAgent {
        final class State: @unchecked Sendable { var current: [String: String] = [:] }
        let state = State()
        return ScriptedAgent { message, agent in
            switch message["method"]?.stringValue {
            case "initialize": agent.reply(to: message, ["protocolVersion": 1])
            case "session/new": agent.reply(to: message, ["sessionId": "s1", "configOptions": AgentConfigTests.options])
            case "session/set_config_option":
                let id = message["params"]?["configId"]?.stringValue ?? ""
                let value = message["params"]?["value"]?.stringValue ?? ""
                state.current[id] = value
                guard case .array(var items) = AgentConfigTests.options else { return }
                for i in items.indices {
                    if let key = items[i]["id"]?.stringValue, let set = state.current[key], case .object(var o) = items[i] {
                        o["currentValue"] = .string(set); items[i] = .object(o)
                    }
                }
                agent.reply(to: message, ["configOptions": .array(items)])
            case "session/prompt":
                agent.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(sampleReply)]])
                agent.reply(to: message, ["stopReason": "end_turn"])
            default: break
            }
        }
    }

    func testSessionAppliesModelAndRecordsItInSummary() async throws {
        let log = AgentLog()
        let make: @Sendable () -> ScriptedAgent = { let a = Self.configAgent(); log.append(a); return a }
        var definition = ACPAgentDefinition(id: "claude-code", displayName: "Claude Code",
                                            locate: { AgentLaunchSpec(executable: URL(fileURLWithPath: "/fake")) }, makeTransport: { _ in make() },
                                            defaultPreferences: ["mode": "default"])
        definition.handshakeTimeout = 2
        let root = temporaryDirectory()
        let workspace = InsightsWorkspace(meetingDirectory: root.appendingPathComponent("m"))
        final class Box: @unchecked Sendable { var insights: MeetingInsights? }
        let box = Box()
        let coordinator = SummaryCoordinator(harness: ACPHarness(definition), queue: SummaryQueueStore(root: root), input: { id in
            SummaryJobInput(meetingID: id, workspace: workspace, transcript: sampleTranscript(), context: InsightsContext(meetingTitle: "S", meetingDate: Date()),
                            preferences: ["model": "haiku"])
        }, completion: { _, insights in box.insights = insights })
        await coordinator.enqueue("m1")
        await coordinator.processDue()
        let sets = log.all.flatMap { $0.sent("session/set_config_option") }.map { "\($0["params"]?["configId"]?.stringValue ?? "")=\($0["params"]?["value"]?.stringValue ?? "")" }
        XCTAssertTrue(sets.contains("model=haiku"))
        XCTAssertTrue(sets.contains("mode=default"), "Claude Code sessions ask first, so PermissionPolicy decides")
        XCTAssertEqual(box.insights?.generatedBy, "Claude Code · Haiku 5.5")
        let reported = await coordinator.agentOptions
        XCTAssertEqual(AgentConfigOption.model(in: reported)?.choices.count, 3, "the probe reports models for Settings")
    }

    func testRegistryFallsBackToClaudeCodeAndNamesCustomAgents() {
        XCTAssertEqual(AgentRegistry.harness(id: "unknown").displayName, "Claude Code")
        XCTAssertEqual(AgentRegistry.harness(id: AgentRegistry.customID, custom: nil).displayName, "Claude Code")
        let custom = AgentRegistry.harness(id: AgentRegistry.customID, custom: .init(name: "", command: "/opt/agents/gemini-acp", arguments: ["--acp"]))
        XCTAssertEqual(custom.displayName, "gemini-acp")
        XCTAssertEqual(HarnessAvailability.notInstalled.userMessage(agentName: "gemini-acp"), "gemini-acp not detected. Install it to enable AI summaries.")
        XCTAssertEqual(HarnessAvailability.unreachable(detail: "").userMessage, "Couldn't reach Claude Code. AI summary will retry.")
    }
}

final class AgentLog: @unchecked Sendable {
    private let lock = NSLock()
    private var agents: [ScriptedAgent] = []
    func append(_ agent: ScriptedAgent) { lock.lock(); agents.append(agent); lock.unlock() }
    var all: [ScriptedAgent] { lock.lock(); defer { lock.unlock() }; return agents }
}
