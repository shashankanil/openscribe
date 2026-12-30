import XCTest
@testable import OpenScribeContext

final class MCPServerTests: XCTestCase {
    private var fixture: FixtureProfile!
    private var server: MCPServer!

    override func setUpWithError() throws {
        fixture = try FixtureProfile()
        let now = fixture.now
        server = MCPServer(root: fixture.root, now: { now })
    }

    override func tearDown() { fixture.remove() }

    private func send(_ message: JSONValue) throws -> JSONValue? {
        guard let line = server.handle(line: message.serialized()) else { return nil }
        XCTAssertFalse(line.contains("\n"), "responses must be single lines")
        return try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
    }

    private func request(_ id: Int, _ method: String, _ params: JSONValue = [:]) throws -> JSONValue {
        try XCTUnwrap(send(["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": params]))
    }

    private func initialize(_ version: String) throws -> JSONValue {
        try request(1, "initialize", ["protocolVersion": .string(version), "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]])
    }

    func testInitializeNegotiatesVersion() throws {
        for version in MCPServer.supportedProtocolVersions {
            XCTAssertEqual(try MCPServer(root: fixture.root).handle(message: ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                                                                "params": ["protocolVersion": .string(version)]])?["result"]?["protocolVersion"]?.stringValue, version)
        }
        let response = try initialize("1999-01-01")
        XCTAssertEqual(response["id"], 1)
        XCTAssertEqual(response["result"]?["protocolVersion"], "2025-11-25")
        XCTAssertEqual(response["result"]?["serverInfo"]?["name"], "openscribe")
        XCTAssertEqual(response["result"]?["capabilities"]?["tools"]?["listChanged"], false)
    }

    func testNotificationsGetNoResponse() throws {
        XCTAssertNil(try send(["jsonrpc": "2.0", "method": "notifications/initialized"]))
        XCTAssertNil(try send(["jsonrpc": "2.0", "method": "notifications/whatever", "params": ["x": 1]]))
        XCTAssertNil(try send(["jsonrpc": "2.0", "id": 9, "result": [:]]), "client responses are ignored")
    }

    func testPingAndUnknownMethod() throws {
        XCTAssertEqual(try request(2, "ping")["result"], [:])
        let unknown = try request(3, "resources/list")
        XCTAssertEqual(unknown["error"]?["code"], -32601)
        XCTAssertEqual(unknown["id"], 3)
    }

    func testMalformedInput() throws {
        let parse = try JSONDecoder().decode(JSONValue.self, from: Data(XCTUnwrap(server.handle(line: "{oops")).utf8))
        XCTAssertEqual(parse["error"]?["code"], -32700)
        XCTAssertEqual(parse["id"], .null)
        XCTAssertEqual(try send(["jsonrpc": "2.0", "id": 4])?["error"]?["code"], -32600)
        XCTAssertNil(server.handle(line: "   "))
    }

    func testToolsListAdvertisesReadOnlyToolsWithSchemas() throws {
        _ = try initialize("2025-06-18")
        let tools = try XCTUnwrap(request(2, "tools/list")["result"]?["tools"]?.arrayValue)
        XCTAssertEqual(tools.compactMap { $0["name"]?.stringValue }, ["search", "fetch", "list_recent", "get_meeting", "list_action_items", "get_attachment", "list_meetings", "list_decisions", "get_transcript"])
        XCTAssertTrue(tools.allSatisfy { $0["annotations"]?["readOnlyHint"] == true && $0["outputSchema"] != nil && $0["inputSchema"] != nil })

        _ = try initialize("2024-11-05")
        let legacy = try XCTUnwrap(request(3, "tools/list")["result"]?["tools"]?.arrayValue)
        XCTAssertTrue(legacy.allSatisfy { $0["outputSchema"] == nil && $0["inputSchema"] != nil })
    }

    func testToolsCall() throws {
        _ = try initialize("2025-06-18")
        let response = try request(5, "tools/call", ["name": "search", "arguments": ["query": "zurich offsite"]])
        let result = try XCTUnwrap(response["result"])
        XCTAssertEqual(result["content"]?.arrayValue?.first?["type"], "text")
        XCTAssertNil(result["isError"])
        let ids = result["structuredContent"]?["results"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
        XCTAssertEqual(Set(ids), [FixtureProfile.dayNoteID, FixtureProfile.planningMeetingID])

        let toolError = try request(6, "tools/call", ["name": "fetch", "arguments": ["id": "missing"]])
        XCTAssertEqual(toolError["result"]?["isError"], true)

        XCTAssertEqual(try request(7, "tools/call", ["name": "nope", "arguments": [:]])["error"]?["code"], -32602)
        XCTAssertEqual(try request(8, "tools/call", ["arguments": [:]])["error"]?["code"], -32602)
        XCTAssertEqual(try request(9, "tools/call", ["name": "search", "arguments": "query"])["error"]?["code"], -32602)
    }

    func testStringIDsAndBatches() throws {
        let batch: JSONValue = [
            ["jsonrpc": "2.0", "id": "a", "method": "ping"],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": "b", "method": "tools/call", "params": ["name": "list_action_items", "arguments": [:]]],
        ]
        let responses = try XCTUnwrap(send(batch)?.arrayValue)
        XCTAssertEqual(responses.compactMap { $0["id"]?.stringValue }, ["a", "b"])
        XCTAssertEqual(responses[1]["result"]?["structuredContent"]?["actionItems"]?.arrayValue?.count, 2)
    }

    // MARK: Whose downloads

    private var state: URL { fixture.root.appendingPathComponent("cloud-library.json") }

    private func download(_ id: String, _ title: String, folder: String) throws {
        try fixture.writeJSON(["id": id, "kind": "meeting", "title": title, "createdAt": fixture.iso(fixture.now), "body": "", "rev": 7,
                               "summary": "Chose the heliotrope palette.", "transcript": "[00:01] Ann\nheliotrope it is", "actionItems": ["Paint it heliotrope"]],
                              to: fixture.root.appendingPathComponent("CloudLibrary/\(folder)/\(id).json"))
    }

    /// Everything the tools say about downloaded meetings.
    private func answers() throws -> String {
        var text = ""
        for (tool, arguments) in [("search", ["query": "heliotrope"]), ("fetch", ["id": "a"]), ("fetch", ["id": "b"]), ("get_meeting", ["id": "a"]),
                                  ("get_meeting", ["id": "b"]), ("get_transcript", ["id": "a"]), ("get_transcript", ["id": "b"]), ("list_recent", [:]),
                                  ("list_meetings", [:]), ("list_action_items", [:])] as [(String, JSONValue)] {
            text += try request(9, "tools/call", ["name": .string(tool), "arguments": arguments]).serialized()
        }
        return text
    }

    func testOnlyTheCurrentAccountsDownloadsAreServed() throws {
        try download("a", "Alpha's meeting", folder: "aaa")
        try download("b", "Beta's meeting", folder: "bbb")
        for (folder, mine, other) in [("aaa", "Alpha's meeting", "Beta's meeting"), ("bbb", "Beta's meeting", "Alpha's meeting"), ("aaa", "Alpha's meeting", "Beta's meeting")] {
            // The same process, while the app changes accounts.
            try fixture.writeJSON(["server": "https://cloud.test", "account": ["id": folder], "downloads": [folder]], to: state)
            let text = try answers()
            XCTAssertTrue(text.contains(mine), folder)
            XCTAssertFalse(text.contains(other), folder)
        }
    }

    func testDownloadsNobodyCanAttributeAreNotServed() throws {
        try download("a", "Alpha's meeting", folder: "aaa")
        try download("b", "Beta's meeting", folder: "")
        try download("c", "Gamma's meeting", folder: "unknown")
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("outside"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.root.appendingPathComponent("CloudLibrary/b.json"), to: fixture.root.appendingPathComponent("outside/b.json"))
        for contents in [nil, "", "{ not json", "{}", #"{"downloads":["aaa"]}"#, #"{"account":{"id":"x"},"downloads":["unknown","../outside",".."]}"#] {
            try? FileManager.default.removeItem(at: state)
            if let contents { try Data(contents.utf8).write(to: state) }
            let text = try answers()
            for name in ["Alpha's", "Beta's", "Gamma's"] { XCTAssertFalse(text.contains(name), "\(name) with \(contents ?? "no file")") }
            XCTAssertTrue(text.contains(FixtureProfile.planningMeetingID), "What was recorded here stays")
        }
    }

    func testNothingIsMissingWhileAnotherProcessMovesFiles() throws {
        let ids = (0..<150).map { "m\($0)" }
        try fixture.writeJSON(["account": ["id": "one"], "downloads": ["aaa", ""]], to: state)
        let root = fixture.root, local = ContextLibrary.load(root: root).documents.count
        for id in ids { try download(id, id, folder: "") }
        let flag = NSLock()
        nonisolated(unsafe) var moving = true
        let done = expectation(description: "moved")
        DispatchQueue.global().async {
            try? CloudDownloads.move(from: "", to: "aaa", in: root)
            flag.withLock { moving = false }
            done.fulfill()
        }
        while flag.withLock({ moving }) { XCTAssertEqual(ContextLibrary.load(root: root).documents.count, local + ids.count) }
        wait(for: [done], timeout: 10)
    }

    func testEverythingIsServedOnceWhileFilesAreMoved() throws {
        // Written by the version before accounts had folders.
        try download("a", "Alpha's meeting", folder: "")
        try download("b", "Beta's meeting", folder: "")
        try fixture.writeJSON(["server": "https://cloud.test", "account": ["id": "one"]], to: state)
        XCTAssertTrue(try answers().contains("Alpha's meeting"))
        // Halfway: one moved, one copy newer than the other.
        try download("a", "Alpha's newer meeting", folder: "aaa")
        try fixture.touch(fixture.root.appendingPathComponent("CloudLibrary/a.json"), fixture.ago(hours: 1))
        try fixture.writeJSON(["server": "https://cloud.test", "account": ["id": "one"], "downloads": ["aaa", ""]], to: state)
        let text = try answers()
        XCTAssertTrue(text.contains("Alpha's newer meeting"))
        XCTAssertFalse(text.contains("Alpha's meeting"))
        XCTAssertTrue(text.contains("Beta's meeting"))
    }
}
