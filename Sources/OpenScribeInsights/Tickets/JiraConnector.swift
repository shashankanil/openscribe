import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Jira Cloud create request follows issue-tracker-jira/src/server/JiraIssueTracker.ts (MIT).
public struct JiraConnector: TicketConnector {
    public let platform: MeetingInsights.TicketPlatform = .jira
    private let site: URL; private let email: String; private let apiToken: String; private let http: HTTPClient
    public init(site: URL, email: String, apiToken: String, http: HTTPClient = URLSessionHTTPClient()) { self.site = site; self.email = email; self.apiToken = apiToken; self.http = http }
    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        let url = URL(string: path, relativeTo: site)!
        var req = URLRequest(url: url); req.httpMethod = method; req.setValue("Basic " + Data("\(email):\(apiToken)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization"); req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body { req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await http.send(req)
        // Some endpoints (user/assignable/search) return a bare array; expose it as "values".
        let json = try? JSONSerialization.jsonObject(with: data)
        let value = (json as? [String: Any]) ?? (json as? [Any]).map { ["values": $0] } ?? [:]
        if response.statusCode == 401 { throw TicketError.unauthorized(.jira) }
        if response.statusCode == 429 { throw TicketError.rejected("Jira rate limit reached. Retry-After: \(response.value(forHTTPHeaderField: "Retry-After") ?? "unknown") seconds.") }
        if response.statusCode == 400 { let messages = (value["errorMessages"] as? [String] ?? []) + ((value["errors"] as? [String: Any] ?? [:]).map { "\($0.key): \($0.value)" }); throw TicketError.rejected(messages.joined(separator: "; ")) }
        guard (200..<300).contains(response.statusCode) else { throw TicketError.rejected(String(data: data, encoding: .utf8) ?? "Jira request failed") }
        return value
    }
    public func verify() async throws -> String {
        let me = try await request("/rest/api/3/myself")
        guard let name = me["displayName"] as? String ?? me["emailAddress"] as? String else { throw TicketError.rejected("Jira did not return the signed-in user") }
        return name
    }
    public func destinations() async throws -> [TicketDestination] {
        let projects = try await request("/rest/api/3/project/search?maxResults=50&orderBy=name")["values"] as? [[String: Any]] ?? []
        var result: [TicketDestination] = []
        for project in projects {
            guard let key = project["key"] as? String else { continue }
            let types = try await request("/rest/api/3/issue/createmeta/\(key)/issuetypes")["values"] as? [[String: Any]] ?? []
            for type in types.sorted(by: { ($0["name"] as? String) == "Task" && ($1["name"] as? String) != "Task" }) {
                if let id = type["id"] as? String, let name = type["name"] as? String { result.append(TicketDestination(id: key, name: "\(key) — \(project["name"] as? String ?? key)", secondaryID: id, secondaryName: name)) }
            }
        }
        return result
    }
    public func assignableUsers(projectKey: String, query: String) async throws -> [(id: String, name: String)] {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let values = try await request("/rest/api/3/user/assignable/search?project=\(projectKey)&query=\(q)")["values"] as? [[String: Any]] ?? []
        return values.compactMap { user in guard let id = user["accountId"] as? String else { return nil }; return (id, user["displayName"] as? String ?? id) }
    }
    public func create(_ draft: TicketDraft) async throws -> CreatedTicket {
        guard let destination = draft.destination else { throw TicketError.missingField("a Jira project and issue type") }
        let content = draft.description.components(separatedBy: "\n").map { line -> [String: Any] in
            let link = line.range(of: #"https?://\S+"#, options: .regularExpression).map { String(line[$0]) }
            let text: [String: Any] = ["type": "text", "text": line]
            let node: [String: Any] = ["type": "paragraph", "content": link.map { _ in [["type": "text", "text": line, "marks": [["type": "link", "attrs": ["href": link!]]]]] as [Any] } ?? [text]]
            return node
        }
        var fields: [String: Any] = ["project": ["key": destination.id], "issuetype": ["id": destination.secondaryID ?? ""], "summary": draft.title, "description": ["type": "doc", "version": 1, "content": content]]
        if let date = draft.dueDate { fields["duedate"] = date }; if let assignee = draft.assigneeID { fields["assignee"] = ["accountId": assignee] }
        let value = try await request("/rest/api/3/issue", method: "POST", body: ["fields": fields])
        guard let key = value["key"] as? String else { throw TicketError.rejected("Jira did not return the created issue") }
        return CreatedTicket(platform: .jira, key: key, url: site.appendingPathComponent("browse/\(key)").absoluteString)
    }
}
