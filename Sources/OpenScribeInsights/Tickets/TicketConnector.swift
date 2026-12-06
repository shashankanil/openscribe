import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A ticket to create from one action item. The only initializer takes an `ActionItem`, so decisions,
/// questions or anything else can't reach a ticket platform by construction.
public struct TicketDraft: Equatable, Sendable {
    public let actionItemRef: String
    public var platform: MeetingInsights.TicketPlatform
    public var destination: TicketDestination?
    public var title: String
    public var description: String
    public var assigneeName: String?
    /// Platform-specific assignee id chosen by the user in the confirm sheet (Linear user id, Jira accountId).
    public var assigneeID: String?
    /// yyyy-MM-dd.
    public var dueDate: String?
    /// Plain needs a customer to open a thread for.
    public var customerEmail: String?
    public var customerName: String?
    /// Sent to platforms that support it so a retried Create never makes a second ticket.
    public var idempotencyKey: String { "openscribe-" + actionItemRef.replacingOccurrences(of: "/", with: "-") }

    public init(actionItem: MeetingInsights.ActionItem, meetingID: String, meetingTitle: String, meetingDate: Date,
                platform: MeetingInsights.TicketPlatform, destination: TicketDestination? = nil, context: String? = nil) {
        actionItemRef = "\(meetingID)/\(actionItem.id)"
        self.platform = platform
        self.destination = destination
        title = String(actionItem.text.prefix(250))
        var body = "From the meeting “\(meetingTitle)”"
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        body += " on \(formatter.string(from: meetingDate))"
        if let at = actionItem.at { body += " at \(InsightsTranscript.stamp(at))" }
        body += "."
        if let owner = actionItem.owner { body += "\nOwner: \(owner)" }
        if let dueText = actionItem.dueText { body += "\nDeadline as said: \(dueText)" }
        if let context, !context.isEmpty { body += "\n\n\(context)" }
        if let at = actionItem.at { body += "\n\nopenscribe://meeting/\(meetingID)?t=\(Int(at))" }
        description = body
        assigneeName = actionItem.owner
        dueDate = actionItem.due
    }
}

/// Where a ticket goes: a Linear team (and optional project), a Jira project and issue type, or Plain.
public struct TicketDestination: Equatable, Sendable, Codable, Identifiable {
    public var id: String
    public var name: String
    /// Linear: project id. Jira: issue type id.
    public var secondaryID: String?
    public var secondaryName: String?
    public init(id: String, name: String, secondaryID: String? = nil, secondaryName: String? = nil) {
        self.id = id; self.name = name; self.secondaryID = secondaryID; self.secondaryName = secondaryName
    }
}

public struct CreatedTicket: Equatable, Sendable, Codable {
    public var platform: MeetingInsights.TicketPlatform
    /// Human key: "ENG-482", "PAY-17", or Plain's thread ref.
    public var key: String
    public var url: String
    public init(platform: MeetingInsights.TicketPlatform, key: String, url: String) { self.platform = platform; self.key = key; self.url = url }
}

public enum TicketError: Error, Equatable, LocalizedError {
    case notConnected(MeetingInsights.TicketPlatform)
    case unauthorized(MeetingInsights.TicketPlatform)
    case missingField(String)
    case rejected(String)
    case network(String)
    case inProgress
    public var errorDescription: String? {
        switch self {
        case .notConnected(let platform): return "\(platform.rawValue.capitalized) isn't connected. Add it in Settings → Meetings & AI."
        case .unauthorized(let platform): return "\(platform.rawValue.capitalized) rejected the saved key. Reconnect it in Settings."
        case .missingField(let field): return "Choose \(field) before creating the ticket."
        case .rejected(let message): return message
        case .network(let message): return "Couldn't reach the ticket service: \(message)"
        case .inProgress: return "This ticket is already being created."
        }
    }
}

/// Minimal HTTP seam so connectors are tested without the network.
public protocol HTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPClient: HTTPClient {
    public init() {}
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TicketError.network("No HTTP response") }
        return (data, http)
    }
}

public protocol TicketConnector: Sendable {
    var platform: MeetingInsights.TicketPlatform { get }
    /// Teams/projects (Linear), projects with issue types (Jira), or a single entry (Plain).
    func destinations() async throws -> [TicketDestination]
    func create(_ draft: TicketDraft) async throws -> CreatedTicket
    /// A cheap read-only call that proves the API key works. Returns who/what it is connected as.
    func verify() async throws -> String
}

/// Credential accounts in OpenScribe's CredentialStore. Values never appear in settings, logs or exports.
public enum TicketCredentialAccount {
    public static func account(_ platform: MeetingInsights.TicketPlatform) -> String { "ticket.\(platform.rawValue)" }
}
