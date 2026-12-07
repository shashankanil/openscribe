import Foundation
import XCTest
@testable import OpenScribeInsights

final class AgentInstallerTests: XCTestCase {
    final class Calls: @unchecked Sendable { var specs: [AgentLaunchSpec] = [] }

    /// A Mac with `npm` and `node` in /opt/homebrew/bin; `installed` decides whether the adapter shows up after npm runs.
    private func installer(npm: Bool = true, node: String = "v22.11.0", npmStatus: Int32 = 0, npmOutput: String = "",
                           calls: Calls, directory: URL) -> AgentInstaller {
        let bin = directory.appendingPathComponent("node_modules/.bin").path
        let files: Set<String> = npm ? ["/opt/homebrew/bin/npm", "/opt/homebrew/bin/node"] : []
        let ran = calls
        let locator = AgentLocator(home: URL(fileURLWithPath: "/Users/me"), environment: ["PATH": "/usr/bin:/bin"],
                                   fileExists: { path in files.contains(path) || (path == "\(bin)/claude-agent-acp" && ran.specs.count > 1 && npmStatus == 0) },
                                   isExecutable: { path in files.contains(path) || (path == "\(bin)/claude-agent-acp" && ran.specs.count > 1 && npmStatus == 0) },
                                   contentsOfDirectory: { _ in [] }, readPrefix: { _ in "#!/usr/bin/env node" })
        return AgentInstaller(locator: locator, directory: directory, run: { spec in
            ran.specs.append(spec)
            if spec.executable.lastPathComponent == "node" { return (0, node + "\n") }
            return (npmStatus, npmOutput)
        })
    }

    func testInstallsIntoOpenScribesOwnFolder() async throws {
        let directory = temporaryDirectory().appendingPathComponent("Agents")
        let calls = Calls()
        try await installer(calls: calls, directory: directory).install(package: "@agentclientprotocol/claude-agent-acp", executable: "claude-agent-acp")
        let npm = try XCTUnwrap(calls.specs.last)
        XCTAssertEqual(npm.executable.path, "/opt/homebrew/bin/npm")
        XCTAssertEqual(Array(npm.arguments.prefix(3)), ["install", "--prefix", directory.path])
        XCTAssertEqual(npm.arguments.last, "@agentclientprotocol/claude-agent-acp@latest")
        XCTAssertFalse(npm.arguments.contains("-g"), "never a global install")
        XCTAssertTrue(npm.environment["PATH"]?.contains("/opt/homebrew/bin") == true, "npm's `env node` must find node from a Finder-launched app")
    }

    func testNoNodeMeansNodeMissing() async {
        let calls = Calls()
        do {
            try await installer(npm: false, calls: calls, directory: temporaryDirectory()).install(package: "p", executable: "claude-agent-acp")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AgentInstallError, .nodeMissing)
            XCTAssertTrue(calls.specs.isEmpty)
        }
    }

    func testOldNodeIsRefusedBeforeInstalling() async {
        let calls = Calls()
        do {
            try await installer(node: "v18.19.0", calls: calls, directory: temporaryDirectory()).install(package: "p", executable: "claude-agent-acp")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AgentInstallError, .nodeTooOld(found: "v18.19.0", needed: 22))
            XCTAssertEqual(calls.specs.count, 1, "npm never ran")
        }
    }

    func testNpmFailureKeepsTheEndOfItsOutput() async {
        let calls = Calls()
        do {
            try await installer(npmStatus: 1, npmOutput: "npm error code ENOTFOUND\nnpm error network request failed\n", calls: calls,
                                directory: temporaryDirectory()).install(package: "p", executable: "claude-agent-acp")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AgentInstallError, .failed("npm error code ENOTFOUND npm error network request failed"))
        }
    }

    func testNodeMajorParsing() {
        XCTAssertEqual(AgentInstaller.major("v26.5.0\n"), 26)
        XCTAssertEqual(AgentInstaller.major("v8.1"), 8)
        XCTAssertNil(AgentInstaller.major("garbage"))
    }
}
