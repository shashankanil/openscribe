import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Plain GraphQL endpoint and API-key authorization follow https://www.plain.com/docs/api-reference/graphql.
/// Thread creation and customer upsert inputs follow https://www.plain.com/docs/api-reference/threads/create-thread and https://www.plain.com/docs/api-reference/customers/upsert-customer.
public struct PlainConnector: TicketConnector {
    public let platform: MeetingInsights.TicketPlatform = .plain
    private let apiKey: String; private let http: HTTPClient
    private let endpoint = URL(string: "https://core-api.uk.plain.com/graphql/v1")!
    public init(apiKey: String, http: HTTPClient = URLSessionHTTPClient()) { self.apiKey = apiKey; self.http = http }
    private func call(_ query: String, variables: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: endpoint); req.httpMethod = "POST"; req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization"); req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let (data, response) = try await http.send(req)
        if response.statusCode == 401 || response.statusCode == 403 { throw TicketError.unauthorized(.plain) }
        guard (200..<300).contains(response.statusCode), let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TicketError.rejected(String(data: data, encoding: .utf8) ?? "Plain request failed") }
        if let errors = root["errors"] as? [[String: Any]] { throw TicketError.rejected(errors.compactMap { $0["message"] as? String }.joined(separator: "; ")) }
        return root["data"] as? [String: Any] ?? [:]
    }
    public func verify() async throws -> String {
        // Verify on a real workspace: `myWorkspace` query shape.
        let data = try await call("query { myWorkspace { id name } }", variables: [:])
        guard let name = (data["myWorkspace"] as? [String: Any])?["name"] as? String else { throw TicketError.rejected("Plain did not return the workspace") }
        return name
    }
    public func destinations() async throws -> [TicketDestination] { [TicketDestination(id: "plain", name: "Plain")] }
    public func create(_ draft: TicketDraft) async throws -> CreatedTicket {
        guard let email = draft.customerEmail, !email.isEmpty else { throw TicketError.missingField("the customer's email") }
        // Shapes from plain.com/docs/graphql-reference/mutations/upsertCustomer.md and createThread.md.
        // Plain reports failures in each mutation's `error` field, not only in top-level `errors`.
        let customer = try await call("""
            mutation($input: UpsertCustomerInput!) { upsertCustomer(input: $input) { customer { id } error { message } } }
            """, variables: ["input": ["identifier": ["emailAddress": email],
                                       "onCreate": ["fullName": draft.customerName ?? email, "email": ["email": email, "isVerified": false]],
                                       "onUpdate": [String: Any]()]])
        let upsert = customer["upsertCustomer"] as? [String: Any]
        if let message = (upsert?["error"] as? [String: Any])?["message"] as? String { throw TicketError.rejected(message) }
        guard (upsert?["customer"] as? [String: Any])?["id"] is String else { throw TicketError.rejected("Plain did not return the customer") }
        // Verify on a real workspace: CreateThreadInput field names (customerIdentifier, title, components).
        let input: [String: Any] = ["customerIdentifier": ["emailAddress": email], "title": draft.title,
                                    "components": [["componentText": ["text": draft.description]]]]
        let data = try await call("""
            mutation($input: CreateThreadInput!) { createThread(input: $input) { thread { id ref } error { message } } }
            """, variables: ["input": input])
        let created = data["createThread"] as? [String: Any]
        if let message = (created?["error"] as? [String: Any])?["message"] as? String { throw TicketError.rejected(message) }
        guard let thread = created?["thread"] as? [String: Any], let id = thread["id"] as? String else {
            throw TicketError.rejected("Plain did not return the created thread")
        }
        // Thread has no URL field in the docs; the app opens on the workspace and the ref (e.g. T-123) finds it.
        return CreatedTicket(platform: .plain, key: thread["ref"] as? String ?? id, url: "https://app.plain.com/")
    }
}
