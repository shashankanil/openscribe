import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import OpenScribeInsights
import OpenScribeContext

final class MockHTTPClient: HTTPClient, @unchecked Sendable {
    var requests: [URLRequest] = []
    var responses: [(Data, HTTPURLResponse)] = []
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        return responses.removeFirst()
    }
    func enqueue(_ json: String, status: Int = 200, headers: [String: String] = [:]) {
        responses.append((Data(json.utf8), HTTPURLResponse(url: URL(string: "https://test.invalid")!, statusCode: status, httpVersion: nil, headerFields: headers)!))
    }
}

final class TicketConnectorTests: XCTestCase {
    func testSuggestionFiltersAndExistingRefs() {
        var insights = MeetingInsights()
        insights.actionItems = [MeetingInsights.ActionItem(id: "a", text: "Fix bug"), MeetingInsights.ActionItem(id: "b", text: "customer reply")]
        insights.decisions = [MeetingInsights.Decision(id: "d", text: "ship it")]
        let drafts = TicketSuggester.drafts(for: insights, meetingID: "m", meetingTitle: "M", meetingDate: Date(), connected: [.jira, .plain], existing: ["m/a"])
        XCTAssertEqual(drafts.map(\.actionItemRef), ["m/b"])
        XCTAssertEqual(TicketSuggester.suggest(for: insights.actionItems[0], connected: [.jira]), .jira)
    }
    func testLinearMissingTeam() async {
        let connector = LinearConnector(apiKey: "key", http: MockHTTPClient())
        do { _ = try await connector.create(TicketDraft(actionItem: .init(id: "a", text: "x"), meetingID: "m", meetingTitle: "M", meetingDate: Date(), platform: .linear)); XCTFail() }
        catch { XCTAssertEqual(error as? TicketError, .missingField("a Linear team")) }
    }
    func testPlainMissingEmail() async {
        let connector = PlainConnector(apiKey: "key", http: MockHTTPClient())
        do { _ = try await connector.create(TicketDraft(actionItem: .init(id: "a", text: "x"), meetingID: "m", meetingTitle: "M", meetingDate: Date(), platform: .plain)); XCTFail() }
        catch { XCTAssertEqual(error as? TicketError, .missingField("the customer's email")) }
    }
    func testJiraMissingDestination() async {
        let connector = JiraConnector(site: URL(string: "https://x.atlassian.net")!, email: "a", apiToken: "b", http: MockHTTPClient())
        do { _ = try await connector.create(TicketDraft(actionItem: .init(id: "a", text: "x"), meetingID: "m", meetingTitle: "M", meetingDate: Date(), platform: .jira)); XCTFail() }
        catch { XCTAssertEqual(error as? TicketError, .missingField("a Jira project and issue type")) }
    }
}

final class TicketRequestShapeTests: XCTestCase {
    func draft(_ platform: MeetingInsights.TicketPlatform, destination: TicketDestination?) -> TicketDraft {
        var item = MeetingInsights.ActionItem(id: "a1", text: "Fix the Phone Link crash on Samsung")
        item.owner = "Arjun"; item.due = "2026-12-10"; item.at = 35
        var draft = TicketDraft(actionItem: item, meetingID: "M-1", meetingTitle: "Launch sync", meetingDate: Date(timeIntervalSince1970: 1_765_000_000),
                                platform: platform, destination: destination)
        draft.assigneeID = "user-7"
        return draft
    }

    func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    func testDraftCarriesMeetingContextAndJumpLink() {
        let d = draft(.linear, destination: nil)
        XCTAssertEqual(d.actionItemRef, "M-1/a1")
        XCTAssertEqual(d.idempotencyKey, "openscribe-M-1-a1")
        XCTAssertTrue(d.description.contains("Launch sync"))
        XCTAssertTrue(d.description.contains("Owner: Arjun"))
        XCTAssertTrue(d.description.contains("openscribe://meeting/M-1?t=35"))
        XCTAssertEqual(d.dueDate, "2026-12-10")
    }

    func testLinearSendsPersonalKeyWithoutBearerAndIssueCreateInput() async throws {
        let http = MockHTTPClient()
        http.enqueue(#"{"data":{"issueCreate":{"issue":{"identifier":"ENG-482","url":"https://linear.app/x/issue/ENG-482"}}}}"#)
        let created = try await LinearConnector(apiKey: "lin_api_123", http: http)
            .create(draft(.linear, destination: TicketDestination(id: "team-1", name: "ENG", secondaryID: "proj-9", secondaryName: "Phone Link")))
        XCTAssertEqual(created, CreatedTicket(platform: .linear, key: "ENG-482", url: "https://linear.app/x/issue/ENG-482"))
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "lin_api_123")
        let input = try XCTUnwrap((try body(request)["variables"] as? [String: Any])?["input"] as? [String: Any])
        XCTAssertEqual(input["teamId"] as? String, "team-1")
        XCTAssertEqual(input["projectId"] as? String, "proj-9")
        XCTAssertEqual(input["assigneeId"] as? String, "user-7")
        XCTAssertEqual(input["dueDate"] as? String, "2026-12-10")
        XCTAssertTrue((try body(request)["query"] as? String)?.contains("issueCreate") == true)
    }

    func testLinearMapsAuthAndGraphQLErrors() async {
        let http = MockHTTPClient()
        http.enqueue("{}", status: 401)
        http.enqueue(#"{"errors":[{"message":"Team not found"}]}"#)
        let connector = LinearConnector(apiKey: "k", http: http)
        let d = draft(.linear, destination: TicketDestination(id: "t", name: "T"))
        do { _ = try await connector.create(d); XCTFail() } catch { XCTAssertEqual(error as? TicketError, .unauthorized(.linear)) }
        do { _ = try await connector.create(d); XCTFail() } catch { XCTAssertEqual(error as? TicketError, .rejected("Team not found")) }
    }

    func testJiraPostsADFIssueWithBasicAuth() async throws {
        let http = MockHTTPClient()
        http.enqueue(#"{"id":"10001","key":"APP-17"}"#, status: 201)
        let created = try await JiraConnector(site: URL(string: "https://acme.atlassian.net")!, email: "me@acme.com", apiToken: "tok", http: http)
            .create(draft(.jira, destination: TicketDestination(id: "APP", name: "APP", secondaryID: "10002", secondaryName: "Task")))
        XCTAssertEqual(created, CreatedTicket(platform: .jira, key: "APP-17", url: "https://acme.atlassian.net/browse/APP-17"))
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://acme.atlassian.net/rest/api/3/issue")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic " + Data("me@acme.com:tok".utf8).base64EncodedString())
        let fields = try XCTUnwrap(try body(request)["fields"] as? [String: Any])
        XCTAssertEqual((fields["project"] as? [String: Any])?["key"] as? String, "APP")
        XCTAssertEqual((fields["issuetype"] as? [String: Any])?["id"] as? String, "10002")
        XCTAssertEqual(fields["duedate"] as? String, "2026-12-10")
        XCTAssertEqual((fields["assignee"] as? [String: Any])?["accountId"] as? String, "user-7")
        let description = try XCTUnwrap(fields["description"] as? [String: Any])
        XCTAssertEqual(description["type"] as? String, "doc")
        XCTAssertEqual(description["version"] as? Int, 1)
    }

    func testJiraReportsFieldErrors() async {
        let http = MockHTTPClient()
        http.enqueue(#"{"errorMessages":[],"errors":{"duedate":"Field 'duedate' cannot be set."}}"#, status: 400)
        let connector = JiraConnector(site: URL(string: "https://acme.atlassian.net")!, email: "a", apiToken: "b", http: http)
        do { _ = try await connector.create(draft(.jira, destination: TicketDestination(id: "APP", name: "APP", secondaryID: "1"))); XCTFail() }
        catch { XCTAssertEqual(error as? TicketError, .rejected("duedate: Field 'duedate' cannot be set.")) }
    }
}

final class PlainConnectorTests: XCTestCase {
    func testUpsertsCustomerThenCreatesThread() async throws {
        let http = MockHTTPClient()
        http.enqueue(#"{"data":{"upsertCustomer":{"customer":{"id":"c_1"},"error":null}}}"#)
        http.enqueue(#"{"data":{"createThread":{"thread":{"id":"th_1","ref":"T-42"},"error":null}}}"#)
        var draft = TicketDraft(actionItem: .init(id: "a", text: "Reply to Acme about refunds"), meetingID: "m", meetingTitle: "M", meetingDate: Date(), platform: .plain)
        draft.customerEmail = "ops@acme.com"
        let created = try await PlainConnector(apiKey: "plainApiKey_x", http: http).create(draft)
        XCTAssertEqual(created.key, "T-42")
        XCTAssertEqual(http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer plainApiKey_x")
        let upsert = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(http.requests[0].httpBody)) as? [String: Any])
        let input = try XCTUnwrap((upsert["variables"] as? [String: Any])?["input"] as? [String: Any])
        XCTAssertEqual((input["identifier"] as? [String: Any])?["emailAddress"] as? String, "ops@acme.com")
        XCTAssertNotNil(input["onCreate"])
        XCTAssertFalse((String(data: http.requests[1].httpBody ?? Data(), encoding: .utf8) ?? "").contains("appUrl"), "no undocumented fields")
    }

    func testMutationErrorIsReported() async {
        let http = MockHTTPClient()
        http.enqueue(#"{"data":{"upsertCustomer":{"customer":null,"error":{"message":"Missing permission customer:create"}}}}"#)
        var draft = TicketDraft(actionItem: .init(id: "a", text: "x"), meetingID: "m", meetingTitle: "M", meetingDate: Date(), platform: .plain)
        draft.customerEmail = "ops@acme.com"
        do { _ = try await PlainConnector(apiKey: "k", http: http).create(draft); XCTFail() }
        catch { XCTAssertEqual(error as? TicketError, .rejected("Missing permission customer:create")) }
    }
}

final class TicketVerifyTests: XCTestCase {
    func testVerifyReturnsAccountAndRejectsBadKeys() async throws {
        let http = MockHTTPClient()
        http.enqueue(#"{"data":{"viewer":{"name":"Shashank","email":"s@x.com"}}}"#)
        http.enqueue("{}", status: 401)
        let linear = LinearConnector(apiKey: "lin_api_x", http: http)
        let name = try await linear.verify()
        XCTAssertEqual(name, "Shashank")
        do { _ = try await linear.verify(); XCTFail() } catch { XCTAssertEqual(error as? TicketError, .unauthorized(.linear)) }

        let jiraHTTP = MockHTTPClient()
        jiraHTTP.enqueue(#"{"accountId":"1","displayName":"Shashank A"}"#)
        let jiraName = try await JiraConnector(site: URL(string: "https://acme.atlassian.net")!, email: "a", apiToken: "b", http: jiraHTTP).verify()
        XCTAssertEqual(jiraName, "Shashank A")
        XCTAssertEqual(jiraHTTP.requests.first?.url?.path, "/rest/api/3/myself")
    }

    func testJiraAssignableUsersReadsBareArray() async throws {
        let http = MockHTTPClient()
        http.enqueue(#"[{"accountId":"557058:abc","displayName":"Arjun Mehta"},{"accountId":"557058:def","displayName":"Priya Raman"}]"#)
        let users = try await JiraConnector(site: URL(string: "https://acme.atlassian.net")!, email: "a", apiToken: "b", http: http)
            .assignableUsers(projectKey: "PAY", query: "a")
        XCTAssertEqual(users.map(\.name), ["Arjun Mehta", "Priya Raman"])
        XCTAssertEqual(users.first?.id, "557058:abc")
        XCTAssertEqual(http.requests.first?.url?.path, "/rest/api/3/user/assignable/search")
    }
}
