import Foundation

/// `openscribe://meeting/<id>?t=<seconds>` — the jump-to-audio links written into summaries, tickets and
/// the Obsidian decision log.
public struct MeetingDeepLink: Equatable, Sendable {
    public var meetingID: String
    public var time: Double?

    public init(meetingID: String, time: Double? = nil) { self.meetingID = meetingID; self.time = time }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == "openscribe", url.host?.lowercased() == "meeting" else { return nil }
        let id = url.pathComponents.filter { $0 != "/" }.first ?? ""
        guard UUID(uuidString: id) != nil || id.range(of: #"^[A-Za-z0-9-]{1,64}$"#, options: .regularExpression) != nil else { return nil }
        meetingID = id
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "t" }?.value
        time = value.flatMap(Double.init).map { max(0, $0) }
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "openscribe"
        components.host = "meeting"
        components.path = "/" + meetingID
        if let time { components.queryItems = [URLQueryItem(name: "t", value: String(Int(time)))] }
        return components.url!
    }
}
