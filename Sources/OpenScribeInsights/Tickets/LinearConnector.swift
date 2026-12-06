import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import OpenScribeContext

/// Request shapes follow issue-tracker-linear/src/server/LinearApi.graphql:4-12 (MIT).
public struct LinearConnector: TicketConnector {
    public let platform: MeetingInsights.TicketPlatform = .linear
    private let apiKey: String
    private let http: HTTPClient
    private let endpoint = URL(string: "https://api.linear.app/graphql")!
    public init(apiKey: String, http: HTTPClient = URLSessionHTTPClient()) { self.apiKey = apiKey; self.http = http }
    private func call(_ query: String, variables: [String: Any] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: endpoint); request.httpMethod = "POST"
        request.setValue(apiKey.hasPrefix("lin_oauth") ? "Bearer \(apiKey)" : apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let (data, response) = try await http.send(request)
        if response.statusCode == 401 || response.statusCode == 403 { throw TicketError.unauthorized(.linear) }
        guard (200..<300).contains(response.statusCode), let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TicketError.rejected(String(data: data, encoding: .utf8) ?? "Linear request failed") }
        if let errors = root["errors"] as? [[String: Any]] { throw TicketError.rejected(errors.compactMap { $0["message"] as? String }.joined(separator: "; ")) }
        return root["data"] as? [String: Any] ?? [:]
    }
    public func verify() async throws -> String {
        let data = try await call("query { viewer { name email } }")
        let viewer = data["viewer"] as? [String: Any]
        guard let name = viewer?["name"] as? String else { throw TicketError.rejected("Linear did not return the signed-in user") }
        return name
    }
    public func destinations() async throws -> [TicketDestination] {
        let data = try await call("query { teams(first: 250) { nodes { id key name projects(first: 100) { nodes { id name } } } } }")
        return ((data["teams"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).flatMap { team -> [TicketDestination] in
            guard let id = team["id"] as? String, let name = team["name"] as? String else { return [] }
            let label = "\(team["key"] as? String ?? "") — \(name)"
            let base = [TicketDestination(id: id, name: label)]
            let projects = ((team["projects"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).compactMap { p -> TicketDestination? in guard let pid = p["id"] as? String, let pn = p["name"] as? String else { return nil }; return TicketDestination(id: id, name: label, secondaryID: pid, secondaryName: pn) }
            return base + projects
        }
    }
    public func users(teamID: String) async throws -> [(id: String, name: String)] {
        let data = try await call("query($id: String!) { team(id: $id) { members { nodes { id name } } } }", variables: ["id": teamID])
        return ((((data["team"] as? [String: Any])?["members"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []).compactMap { guard let id = $0["id"] as? String, let name = $0["name"] as? String else { return nil }; return (id, name) }
    }
    public func create(_ draft: TicketDraft) async throws -> CreatedTicket {
        guard let destination = draft.destination else { throw TicketError.missingField("a Linear team") }
        // Linear has no create idempotency header; the caller de-duplicates by stored ticket ref.
        var input: [String: Any] = ["teamId": destination.id, "title": draft.title, "description": draft.description]
        if let id = destination.secondaryID { input["projectId"] = id }; if let id = draft.assigneeID { input["assigneeId"] = id }; if let date = draft.dueDate { input["dueDate"] = date }
        let data = try await call("mutation($input: IssueCreateInput!) { issueCreate(input: $input) { issue { identifier url } } }", variables: ["input": input])
        guard let issue = ((data["issueCreate"] as? [String: Any])?["issue"] as? [String: Any]), let key = issue["identifier"] as? String, let url = issue["url"] as? String else { throw TicketError.rejected("Linear did not return the created issue") }
        return CreatedTicket(platform: .linear, key: key, url: url)
    }
}
