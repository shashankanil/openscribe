import Foundation

/// What Settings says about sync: which rows there are and how they read. Pure.
struct CloudSyncStatus: Equatable {
    struct Notice: Equatable {
        var title: String
        var detail: String
    }

    /// How many notes and meetings something is about.
    struct Documents: Equatable {
        var notes = 0
        var meetings = 0

        var total: Int { notes + meetings }

        /// "1 note", "3 meetings" or "128 notes and meetings".
        var label: String {
            if meetings == 0 { return "\(notes) \(notes == 1 ? "note" : "notes")" }
            if notes == 0 { return "\(meetings) \(meetings == 1 ? "meeting" : "meetings")" }
            return "\(total) notes and meetings"
        }
    }

    /// The signed-in address.
    var email: String
    var access: CloudSyncController.Access = .unknown
    var enabled = true
    var syncing = false
    var failed = false
    var mediaProgress: String?
    var documentCount: Int?
    var lastSync: Date?
    /// Documents waiting for `heldAccount`. Nil while the account isn't confirmed, so nothing is offered to the wrong one.
    var held = Documents()
    var heldAccount: String?
    var refused = Documents()
    var firstRefusedTitle: String?

    /// The session can only upload, and signing in again changes that.
    var signInAgain: Notice? {
        guard access == .uploadOnly(.signInAgain) else { return nil }
        return Notice(title: "Sign in again to get notes from your other devices",
                      detail: enabled ? "\(email). This Mac is still uploading; it can’t download until you sign in."
                          : "\(email). This Mac can’t download until you sign in.")
    }

    var heldNotice: Notice? {
        guard held.total > 0, let heldAccount else { return nil }
        let one = held.total == 1
        return Notice(title: "\(held.label) \(one ? "is" : "are") only on this Mac",
                      detail: "\(one ? "It was" : "They were") here before you signed in to this account. "
                          + "Add \(one ? "it" : "them") to \(heldAccount), or leave \(one ? "it" : "them") on this Mac.")
    }

    var refusedNotice: Notice? {
        guard enabled, refused.total > 0, let firstRefusedTitle else { return nil }
        let title = "“\(Self.shortened(firstRefusedTitle))”"
        let safe = refused.total == 1 ? "\(title) is still safe on this Mac." : "\(title) and \(refused.total - 1) more are still safe on this Mac."
        // Not while other documents wait too.
        return Notice(title: "\(refused.label) \(refused.total == 1 ? "is" : "are") too long to sync",
                      detail: heldNotice == nil && !failed ? safe + " Everything else is syncing." : safe)
    }

    func syncDetail(now: Date = Date()) -> String {
        var uploadOnly = false
        if case .uploadOnly = access { uploadOnly = true }
        if !enabled {
            return uploadOnly ? "Paused. Turn on to upload changes automatically." : "Paused. Turn on to upload and download changes automatically."
        }
        if let mediaProgress { return mediaProgress + "…" }
        if syncing { return "Syncing…" }
        var parts: [String] = uploadOnly ? ["Uploading only"] : []
        if let documentCount { parts.append("\(documentCount) in the cloud") }
        parts.append(lastSync.map { "synced \(Self.ago($0, now: now))" } ?? "not synced yet")
        let text = parts.joined(separator: " · ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    static func ago(_ date: Date, now: Date) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// A title can be what's too long.
    private static func shortened(_ title: String) -> String { title.count > 60 ? title.prefix(60).trimmingCharacters(in: .whitespaces) + "…" : title }
}

/// What the delete alerts say. Other devices are mentioned only when the deletion reaches them.
enum DeleteMessage {
    static func note(isDay: Bool, synced: Bool) -> String {
        switch (isDay, synced) {
        case (false, true): "This deletes the note from this Mac and your other synced devices."
        case (false, false): "This permanently removes the note from this Mac."
        case (true, true): "This removes every dictation, screenshot, and entry from this day, on this Mac and your other synced devices. Linked meetings are kept."
        case (true, false): "This removes every dictation, screenshot, and entry from this day. Linked meetings are kept."
        }
    }

    /// - Parameter synced: how many of the notes other devices lose too.
    static func allNotes(count: Int, synced: Int) -> String {
        let notes = "\(count) \(count == 1 ? "note" : "notes")"
        if synced <= 0 { return "This permanently removes your local notes. Meetings and provider keys are kept." }
        if synced >= count { return "This deletes \(notes) from this Mac and your other synced devices. Meetings and provider keys are kept." }
        return "This deletes \(notes) from this Mac, and \(synced) of them from your other synced devices. Meetings and provider keys are kept."
    }
}
