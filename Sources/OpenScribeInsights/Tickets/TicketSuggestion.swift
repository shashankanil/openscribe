import Foundation

public enum TicketSuggester {
    public static func suggest(for item: MeetingInsights.ActionItem, connected: Set<MeetingInsights.TicketPlatform>) -> MeetingInsights.TicketPlatform? {
        if let proposed = item.suggestedPlatform, connected.contains(proposed) { return proposed }
        let text = item.text.lowercased()
        if ["customer", "client", "ticket", "support", "reply"].contains(where: text.contains) { return connected.contains(.plain) ? .plain : nil }
        if ["bug", "fix", "crash", "deploy", "ship", "implement", "api", "build"].contains(where: text.contains) { return connected.contains(.linear) ? .linear : (connected.contains(.jira) ? .jira : nil) }
        return nil
    }
    /// Draft only action items; decisions have no path into this function.
    public static func drafts(for insights: MeetingInsights, meetingID: String, meetingTitle: String, meetingDate: Date, connected: Set<MeetingInsights.TicketPlatform>, existing: Set<String> = []) -> [TicketDraft] {
        insights.actionItems.compactMap { item in
            let ref = "\(meetingID)/\(item.id)"
            guard !existing.contains(ref), let platform = suggest(for: item, connected: connected) else { return nil }
            return TicketDraft(actionItem: item, meetingID: meetingID, meetingTitle: meetingTitle, meetingDate: meetingDate, platform: platform)
        }
    }
}
