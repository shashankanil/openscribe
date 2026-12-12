import AppKit
import SwiftUI

/// Markdown stays plain text in meeting.json and exports. TextKit provides selection,
/// undo, spelling and wrapping, with one outer scroll view for the whole page.
struct MeetingEditor: View {
    let title: String
    let prompt: String
    @Binding var text: String
    var minimumHeight: CGFloat = 80
    var autofocus = false
    @State private var target = EditorTarget()

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 2) {
                Text(title).font(.system(size: 17, weight: .semibold)).tracking(-0.3)
                Spacer(minLength: 4)
                ForEach(MeetingBlock.allCases, id: \.self) { block in
                    FlowIconButton(symbol: block.icon, help: block.label, size: 25) {
                        target.view?.format(block)
                    }
                }
            }
            ZStack(alignment: .topLeading) {
                if text.isEmpty {
                    Text(prompt).font(.system(size: 15)).lineSpacing(5).foregroundStyle(FlowTheme.inkFaint)
                        .fixedSize(horizontal: false, vertical: true).allowsHitTesting(false)
                }
                MeetingTextView(text: $text, title: title, target: target, autofocus: autofocus, minimumHeight: minimumHeight)
                    .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .topLeading)
            }
        }
    }
}

enum MeetingBlock: String, CaseIterable {
    case heading = "### ", bullet = "- ", task = "- [ ] ", quote = "> "

    var icon: String {
        switch self {
        case .heading: "textformat.size.larger"
        case .bullet: "list.bullet"
        case .task: "checklist"
        case .quote: "text.quote"
        }
    }

    var label: String {
        switch self {
        case .heading: "Heading"
        case .bullet: "Bulleted list"
        case .task: "Checklist"
        case .quote: "Quote"
        }
    }

    static func prefix(of line: String) -> String {
        ["- [ ] ", "- [x] ", "### ", "## ", "# ", "- ", "> "].first { line.hasPrefix($0) } ?? ""
    }

    func toggled(_ lines: String) -> String {
        let parts = lines.components(separatedBy: "\n")
        let remove = parts.allSatisfy { Self.prefix(of: $0) == rawValue }
        return parts.map { line in
            (remove ? "" : rawValue) + line.dropFirst(Self.prefix(of: line).count)
        }.joined(separator: "\n")
    }
}

@MainActor private final class EditorTarget {
    weak var view: MeetingTextArea?
}

private struct MeetingTextView: NSViewRepresentable {
    @Binding var text: String
    let title: String
    let target: EditorTarget
    let autofocus: Bool
    let minimumHeight: CGFloat

    func makeNSView(context: Context) -> MeetingTextArea {
        let view = MeetingTextArea(frame: .zero)
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.setAccessibilityLabel(title)
        view.restyle()
        target.view = view
        if autofocus {
            DispatchQueue.main.async { [weak view] in view?.window?.makeFirstResponder(view) }
        }
        return view
    }

    func updateNSView(_ view: MeetingTextArea, context: Context) {
        view.onEdit = { text = $0 }
        view.isEditable = context.environment.isEnabled
        guard !view.hasMarkedText(), view.string != text else { return }
        let cursor = view.selectedRange().location
        view.string = text
        view.restyle()
        view.setSelectedRange(NSRange(location: min(cursor, (text as NSString).length), length: 0))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: MeetingTextArea, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let layout = view.layoutManager, let container = view.textContainer else { return nil }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let height = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        return CGSize(width: width, height: max(minimumHeight, ceil(height) + 5))
    }
}

final class MeetingTextArea: NSTextView {
    var onEdit: ((String) -> Void)?

    // Reveal the Markdown heading marker during editing, keeping the page quiet while reading.
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        restyle(editing: true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        restyle(editing: false)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let source = string as NSString
        let offset = characterIndexForInsertion(at: point)
        if isEditable, offset < source.length {
            let line = source.lineRange(for: NSRange(location: offset, length: 0))
            let prefix = MeetingBlock.prefix(of: source.substring(with: line))
            if offset >= line.location + 2, offset < line.location + 6, prefix == "- [ ] " || prefix == "- [x] " {
                window?.makeFirstResponder(self)
                insertText(prefix == "- [ ] " ? "x" : " ", replacementRange: NSRange(location: line.location + 3, length: 1))
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        guard !hasMarkedText() else { return }
        restyle()
        onEdit?(string)
        DispatchQueue.main.async { [weak self] in
            guard let self, window?.firstResponder === self else { return }
            scrollRangeToVisible(selectedRange())
        }
    }

    func restyle(editing: Bool? = nil) {
        guard let storage = textStorage else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        paragraph.paragraphSpacing = 2
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15),
                                                   .paragraphStyle: paragraph, .foregroundColor: NSColor(FlowTheme.ink)]
        let source = string as NSString
        storage.beginEditing()
        storage.setAttributes(body, range: NSRange(location: 0, length: source.length))
        var start = 0
        while start < source.length {
            let range = source.lineRange(for: NSRange(location: start, length: 0))
            let prefix = MeetingBlock.prefix(of: source.substring(with: range))
            if source.character(at: start) == 10 {
                storage.addAttribute(.font, value: NSFont.systemFont(ofSize: 6), range: range)
            } else if prefix.hasPrefix("#") {
                storage.addAttribute(.font, value: NSFont.systemFont(ofSize: 16, weight: .semibold), range: range)
            } else if prefix == "> " || prefix == "- [x] " {
                storage.addAttribute(.foregroundColor, value: NSColor(FlowTheme.inkMuted), range: range)
            }
            if !prefix.isEmpty {
                let hide = prefix.hasPrefix("#") && !(editing ?? (window?.firstResponder === self))
                storage.addAttributes([.foregroundColor: hide ? NSColor.clear : NSColor(FlowTheme.accent),
                                       .font: NSFont.systemFont(ofSize: hide ? 0.1 : 13, weight: .medium)],
                                      range: NSRange(location: start, length: prefix.utf16.count))
            }
            start = NSMaxRange(range)
        }
        storage.endEditing()
        typingAttributes = body
        invalidateIntrinsicContentSize()
    }

    func format(_ block: MeetingBlock) {
        window?.makeFirstResponder(self)
        let source = string as NSString
        let selection = selectedRange()
        var range = source.lineRange(for: selection)
        if range.length > 0, source.character(at: NSMaxRange(range) - 1) == 10 { range.length -= 1 }
        let replacement = block.toggled(source.substring(with: range))
        insertText(replacement, replacementRange: range)
        if selection.length > 0 { setSelectedRange(NSRange(location: range.location, length: replacement.utf16.count)) }
    }

    override func insertNewline(_ sender: Any?) {
        let selection = selectedRange()
        let source = string as NSString
        let range = source.lineRange(for: selection)
        let line = source.substring(with: range)
        let prefix = MeetingBlock.prefix(of: line)
        guard selection.length == 0, !prefix.isEmpty, !prefix.hasPrefix("#"),
              selection.location >= range.location + prefix.utf16.count else { super.insertNewline(sender); return }
        if line.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            insertText("", replacementRange: NSRange(location: range.location, length: prefix.utf16.count))
        } else {
            insertText("\n" + (prefix == "- [x] " ? "- [ ] " : prefix), replacementRange: selection)
        }
    }
}
