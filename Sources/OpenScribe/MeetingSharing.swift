import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

/// A share is an explicit snapshot. Never encode the record, source audio, raw text or invitees.
struct MeetingShare: Codable, Equatable {
    let title: String
    let date: String
    let duration: String
    let summary: String?
    let notes: String?
    let transcript: String?

    struct Selection: Equatable {
        var summary = true
        var notes = false
        var transcript = false
    }

    init(_ record: MeetingRecord, selection: Selection) {
        title = record.title
        date = record.createdAt.formatted(date: .long, time: .shortened)
        duration = FlowFormat.duration(record.duration)
        func trimmed(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        summary = selection.summary ? trimmed(record.editedSummary ?? record.generatedSummary) : nil
        notes = selection.notes ? trimmed(record.userNotes) : nil
        transcript = selection.transcript ? trimmed(record.transcript) : nil
    }

    var isEmpty: Bool { summary == nil && notes == nil && transcript == nil }

    var markdown: String {
        var sections = ["# \(title)", "\(date) · \(duration)"]
        if let summary { sections.append("## Summary\n\n" + summary) }
        if let notes { sections.append("## Notes\n\n" + notes) }
        if let transcript { sections.append("## Transcript\n\n" + transcript) }
        return sections.joined(separator: "\n\n")
    }

    func seal() throws -> (body: Data, fragment: String) {
        let key = SymmetricKey(size: .bits256)
        let box = try AES.GCM.seal(JSONEncoder().encode(self), using: key)
        guard let body = box.combined?.base64EncodedData(), body.count <= 1_500_000 else {
            throw CloudSyncController.CloudError.server(413, "Too long for a link. Choose fewer sections or save a file.")
        }
        let fragment = key.withUnsafeBytes { Data($0).base64EncodedString() }
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return (body, fragment)
    }
}

struct MeetingShareSheet: View {
    let record: MeetingRecord
    let controller: AppController
    @ObservedObject var cloud: CloudSyncController
    @Environment(\.dismiss) private var dismiss
    @State private var selection: MeetingShare.Selection
    @State private var link: URL?
    @State private var busy = false
    @State private var status: String?
    @State private var confirmRevoke = false

    init(record: MeetingRecord, controller: AppController, cloud: CloudSyncController) {
        self.record = record
        self.controller = controller
        self.cloud = cloud
        _selection = State(initialValue: .init(summary: !MeetingShare(record, selection: .init()).isEmpty))
    }

    var body: some View {
        let share = MeetingShare(record, selection: selection)
        VStack(alignment: .leading, spacing: 16) {
            Text("Share meeting").font(.title2.bold())
            Text(record.title).lineLimit(2).foregroundStyle(.secondary)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Summary", isOn: $selection.summary)
                        .disabled((record.editedSummary ?? record.generatedSummary ?? "").isEmpty)
                    Toggle("Transcript", isOn: $selection.transcript).disabled(!record.hasSpeech)
                    Toggle("My notes", isOn: $selection.notes).disabled((record.userNotes ?? "").isEmpty)
                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
            if share.isEmpty {
                Text("Select at least one section to share.").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Save Markdown…") {
                    NoteExporter.save(share.markdown, suggestedName: share.title,
                                      type: UTType(filenameExtension: "md") ?? .plainText, controller: controller)
                }
                Button("Draft email…") { email(share.markdown) }
            }.disabled(share.isEmpty)
            Divider()
            Text("Web link").font(.headline)
            Text("Anyone with the link can read the selected sections for 7 days. Creating a link replaces the previous one. Later edits and local deletion won’t change this copy.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if cloud.signedIn {
                HStack {
                    if let link {
                        Button("Copy link") { FlowFormat.copy(link.absoluteString); status = "Link copied" }
                        Link("Open", destination: link)
                        Button("Email link…") { email(link.absoluteString) }
                    } else {
                        Button("Create link") { publish(share) }.disabled(share.isEmpty)
                    }
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Revoke link…", role: .destructive) { confirmRevoke = true }
                }
            } else if cloud.account == .signingIn {
                Button("Cancel sign-in") { cloud.cancelSignIn() }
            } else {
                Button("Sign in to OpenScribe Cloud…") { cloud.signIn() }
                if let error = cloud.error { Text(error).font(.callout) }
            }
            if let status { Text(status).font(.callout).textSelection(.enabled) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(24).frame(width: 450).disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: selection) { _, _ in link = nil; status = nil }
        .onChange(of: cloud.account) { _, _ in link = nil; status = nil }
        .confirmationDialog("Revoke the current link for this meeting?", isPresented: $confirmRevoke) {
            Button("Revoke link", role: .destructive) { revoke() }
        }
    }

    private func publish(_ share: MeetingShare) {
        busy = true
        status = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                link = try await cloud.shareMeeting(record.id, snapshot: share)
                status = "Link ready. Copy it before closing."
            } catch { status = error.localizedDescription }
        }
    }

    private func revoke() {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await cloud.revokeMeetingLink(record.id)
                link = nil
                status = "No active link for this meeting."
            } catch { status = error.localizedDescription }
        }
    }

    private func email(_ body: String) {
        guard let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [body]) else {
            status = "Set up an email app to draft a message, or save a file."
            return
        }
        service.subject = record.title
        service.perform(withItems: [body])
    }
}
