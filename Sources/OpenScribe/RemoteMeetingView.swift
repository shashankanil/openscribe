import SwiftUI

/// A meeting from another device: everything in it can be read and copied, and nothing can be changed.
struct RemoteMeetingView: View {
    let meeting: RemoteMeeting
    let compact: Bool
    let toggleLibrary: () -> Void
    let copy: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                FlowIconButton(symbol: compact ? "chevron.left" : "sidebar.left",
                               help: compact ? "All meetings" : "Toggle meeting list", action: toggleLibrary)
                Spacer()
                FlowIconButton(symbol: "doc.on.doc", help: "Copy as Markdown", action: copy)
            }.padding(.horizontal, 20).frame(height: 52)
            Rectangle().fill(FlowTheme.line).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    header
                    ForEach(Array(meeting.sections.enumerated()), id: \.offset) { _, section in
                        heading(section.title)
                        ForEach(Array(section.lines.enumerated()), id: \.offset) { _, line in row(line) }
                    }
                    if !meeting.passages.isEmpty {
                        heading("Transcript")
                        ForEach(Array(meeting.passages.enumerated()), id: \.offset) { _, passage in
                            text(Text(String(passage).trimmingCharacters(in: .whitespacesAndNewlines)))
                        }
                    }
                    if meeting.sections.isEmpty && meeting.passages.isEmpty {
                        Text("There’s no summary or transcript yet.").font(.system(size: 14)).foregroundStyle(FlowTheme.inkMuted)
                    }
                }
                .padding(.horizontal, 28).padding(.top, 20).padding(.bottom, 28)
                .frame(maxWidth: 880, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(FlowTheme.ink)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(meeting.title).font(.system(size: 28, weight: .semibold)).tracking(-0.7)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            Text(when).font(.system(size: 12)).foregroundStyle(FlowTheme.inkMuted)
            Text("Recorded on another device. You can read, search and copy it here.")
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FlowTheme.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .padding(.top, 8)
        }
    }

    private var when: String {
        let day = MeetingListing.dayName(meeting.createdAt) ?? meeting.createdAt.formatted(date: .abbreviated, time: .omitted)
        let time = "\(day), \(meeting.createdAt.formatted(date: .omitted, time: .shortened))"
        return meeting.duration > 0 ? "\(time) · \(FlowFormat.minutes(meeting.duration))" : time
    }

    private func heading(_ title: String) -> some View {
        SectionHeading(title: title).padding(.top, 8).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func row(_ line: RemoteMeeting.Line) -> some View {
        let styled = (try? AttributedString(markdown: line.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line.text)
        if line.bullet {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Circle().fill(FlowTheme.accent).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }.accessibilityHidden(true)
                text(Text(styled))
            }
        } else {
            text(Text(styled))
        }
    }

    private func text(_ text: Text) -> some View {
        text.font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}
