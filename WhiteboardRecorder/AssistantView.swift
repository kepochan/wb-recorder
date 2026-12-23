import AppKit
import SwiftUI

@MainActor final class AssistantViewModel: ObservableObject {
    struct Answer: Identifiable, Equatable {
        let id = UUID()
        let time: Date
        let action: String
        var text: String
        /// A local message ("Nothing from the others yet"), not Claude's answer.
        let isNote: Bool
        /// What the user typed, for a typed request (recorded as "Prompt"): it goes into the private note.
        var spoken: String? = nil
        /// Follows something the user asked: the list scrolls to it when it appears.
        var isRequested = true
    }

    @Published var status = ""
    @Published var detail: String?
    @Published var statusIsError = false
    /// Loading, starting Claude or waiting for an answer: the status light pulses.
    @Published var isBusy = false
    @Published var answers: [Answer] = []
    @Published var canRequest = false
    @Published var canWake = false

    // Access for this meeting (Code, Whiteboard), off when it starts.
    /// What the user chose; a change asked mid-answer applies when it ends.
    @Published var access: ClaudeAccess = .none
    /// The toggles can be used (to turn on, or to turn off what is on).
    @Published var canUseCode = false
    @Published var canUseWhiteboard = false
    /// The Wake word pill: on by default when Preferences has a wake word.
    @Published var wakeWordOn = false
    @Published var canUseWakeWord = false
    @Published var wakeWordUnavailableReason: String?
    /// The folder Code would read, for the menu ("Code (repo)").
    @Published var codeFolderName: String?
    /// Why a toggle is off, as help text: the API backend's reason for both,
    /// else the reasons of the unavailable ones.
    @Published var accessUnavailableReason: String?
    @Published var codeUnavailableReason: String?
    @Published var whiteboardUnavailableReason: String?
    /// What Claude wants to do, waiting for Approve / Deny.
    @Published var pendingApproval: String?
    /// The same, untruncated, for the hover help.
    @Published var pendingApprovalFull: String?
    /// An answer is in flight (thinking, streaming, tools or approval).
    @Published var canStop = false
    /// "Reading the code…", "Using Whiteboard…" while a tool runs.
    @Published var toolActivity: String?

    var onWake: () -> Void = {}
    var onPanic: () -> Void = {}
    var onAnalyze: () -> Void = {}
    var onHelp: () -> Void = {}
    var onCheck: () -> Void = {}
    /// True when the request went out: only then does the view clear the field.
    var onTyped: (String) -> Bool = { _ in false }
    var onToggleCode: () -> Void = {}
    var onToggleWhiteboard: () -> Void = {}
    var onToggleWakeWord: () -> Void = {}
    var onApprove: () -> Void = {}
    var onDeny: () -> Void = {}
    var onStop: () -> Void = {}

    /// Answers are kept for the meeting only.
    func reset() {
        status = ""
        detail = nil
        statusIsError = false
        isBusy = false
        answers = []
        canRequest = false
        canWake = false
        access = .none
        canUseCode = false
        canUseWhiteboard = false
        wakeWordOn = false
        canUseWakeWord = false
        wakeWordUnavailableReason = nil
        codeFolderName = nil
        accessUnavailableReason = nil
        codeUnavailableReason = nil
        whiteboardUnavailableReason = nil
        pendingApproval = nil
        pendingApprovalFull = nil
        canStop = false
        toolActivity = nil
    }

    func appendText(_ text: String, to id: UUID) {
        guard let index = answers.firstIndex(where: { $0.id == id }) else { return }
        answers[index].text += text
    }

    func text(of id: UUID) -> String {
        answers.first(where: { $0.id == id })?.text ?? ""
    }
}

/// Read at a glance on a second screen, mid-meeting: the newest answer starts
/// at the top of the list, in full contrast; older ones step back. Every
/// control lives in one dock at the bottom, so the eye and the pointer go to
/// a single place.
struct AssistantView: View {
    /// The answers' readable column (about 80 characters a line).
    static let columnWidth: CGFloat = 680
    /// The window width that fits the column and its 14 pt side margins.
    static let columnWindowWidth: CGFloat = columnWidth + 28

    @ObservedObject var model: AssistantViewModel
    @State private var typed = ""
    @FocusState private var fieldFocused: Bool

    private var canSendTyped: Bool {
        model.canRequest && !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendTyped() {
        guard canSendTyped else { return }
        if model.onTyped(typed) { typed = "" }
    }

    private static let timeFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            Divider()
            answers
            Divider()
            dock
        }
        .frame(minWidth: 340, minHeight: 300)
    }

    // MARK: - Status

    private enum Light { case error, busy, ready, idle }

    private var light: Light {
        if model.statusIsError { return .error }
        if model.isBusy { return .busy }
        if model.canRequest { return .ready }
        return .idle
    }

    private var lightColor: Color {
        switch light {
        case .error: return .red
        case .busy: return .orange
        case .ready: return .green
        case .idle: return .secondary
        }
    }

    private var statusBar: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(lightColor)
                .frame(width: 8, height: 8)
                .opacity(light == .busy ? 0.35 : 1)
                .animation(light == .busy
                           ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true)
                           : .default,
                           value: light)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.status.isEmpty ? "Assistant" : model.status)
                    .font(.callout)
                    .foregroundStyle(model.statusIsError ? Color.red : Color.secondary)
                if let detail = model.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            // What Claude may use in this meeting (Code and Whiteboard off at
            // the start of each one), and whether saying the wake word wakes it
            // (on by default). On the status line, read at a glance.
            HStack(spacing: 6) {
                AccessPill(title: model.codeFolderName.map { "Code · \($0)" } ?? "Code",
                           systemImage: "chevron.left.forwardslash.chevron.right",
                           isOn: model.access.codeFolder != nil,
                           isEnabled: model.canUseCode,
                           help: model.codeUnavailableReason
                               ?? (model.access.codeFolder != nil ? "Claude can read this folder. Click to turn off."
                                                                  : "Let Claude read this code folder"),
                           action: model.onToggleCode)
                AccessPill(title: "Whiteboard",
                           systemImage: "square.and.pencil",
                           isOn: model.access.whiteboard,
                           isEnabled: model.canUseWhiteboard,
                           help: model.whiteboardUnavailableReason
                               ?? (model.access.whiteboard ? "Claude can use Whiteboard. Click to turn off."
                                                           : "Let Claude use your Whiteboard workspace"),
                           action: model.onToggleWhiteboard)
                AccessPill(title: "Wake word",
                           systemImage: "waveform",
                           isOn: model.wakeWordOn,
                           isEnabled: model.canUseWakeWord,
                           help: model.wakeWordUnavailableReason
                               ?? (model.wakeWordOn ? "Saying the wake word wakes Claude. Click to turn off for this meeting."
                                                    : "Let the wake word wake Claude in this meeting"),
                           action: model.onToggleWakeWord)
            }
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Answers

    private static let answersTopPadding: CGFloat = 14
    /// Room under the last line, so it never sits right on the dock.
    private static let answersBottomRoom: CGFloat = 32

    /// The list moves only for a new request, which goes to the top; the
    /// answer then streams in below it while the text being read stays still.
    private var answers: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    if model.answers.isEmpty {
                        emptyState
                    } else {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(model.answers) { answer in
                                let isFirst = answer.id == model.answers.first?.id
                                let isLatest = answer.id == model.answers.last?.id
                                VStack(alignment: .leading, spacing: 0) {
                                    if !isFirst {
                                        Divider().padding(.vertical, 16)
                                    }
                                    entry(answer, isLatest: isLatest)
                                }
                                // Own height only: the Copy button would
                                // stretch into the room reserved below.
                                .fixedSize(horizontal: false, vertical: true)
                                // The latest fills the list, so that it can
                                // reach the top while it is still short.
                                .frame(minHeight: isLatest ? latestMinHeight(viewport.size.height, isFirst: isFirst) : nil,
                                       alignment: .top)
                                .id(answer.id)
                            }
                        }
                        .readableColumn()
                        .padding(.horizontal, 14)
                        .padding(.top, Self.answersTopPadding)
                        .padding(.bottom, Self.answersBottomRoom)
                    }
                }
                .task(id: model.answers.last?.id) {
                    guard let latest = model.answers.last, latest.isRequested else { return }
                    proxy.scrollTo(latest.id, anchor: .top)
                    // The previous answer steps down a text size and reports
                    // its new height just after: put the request back on top.
                    for _ in 0..<3 {
                        try? await Task.sleep(for: .milliseconds(40))
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(latest.id, anchor: .top)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func latestMinHeight(_ viewport: CGFloat, isFirst: Bool) -> CGFloat {
        max(viewport - Self.answersBottomRoom - (isFirst ? Self.answersTopPadding : 0), 0)
    }

    private func entry(_ answer: AssistantViewModel.Answer, isLatest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Self.timeFormat.string(from: answer.time)) · \(answer.action)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if !answer.text.isEmpty {
                    CopyButton(text: AnswerText.plainText(answer.text))
                }
            }
            // No transcript in the window: what the user said stays out of it.
            AnswerText(text: answer.text.isEmpty ? "…" : answer.text,
                       // The latest answer is the one read mid-sentence: larger, full contrast.
                       large: isLatest,
                       secondary: answer.isNote || !isLatest)
        }
        .contextMenu {
            Button("Copy answer") { CopyButton.copy(AnswerText.plainText(answer.text)) }
                .disabled(answer.text.isEmpty)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            hint("Panic", "one sentence you can say right now.")
            hint("Analyze", "what the others just said, or the last few minutes.")
            hint("Bell", "Claude reacts to the last few minutes. The wake word in Preferences does the same.")
            hint("Field", "type a question; Shift-Return for a new line.")
        }
        .font(.callout)
        .readableColumn()
        .padding(14)
    }

    private func hint(_ name: String, _ text: String) -> some View {
        (Text(name).fontWeight(.semibold).foregroundColor(.primary)
         + Text(" — \(text)").foregroundColor(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Dock

    private var dock: some View {
        VStack(spacing: 10) {
            if let approval = model.pendingApproval {
                approvalBar(approval, full: model.pendingApprovalFull ?? approval)
            }
            HStack(spacing: 8) {
                // Panic is the one reached for under pressure. Its colour is
                // drawn, not tinted: macOS greys a prominent button out
                // whenever its window is not key, and this window rarely is —
                // the user is in the video call.
                Button { model.onPanic() } label: {
                    Label("Panic", systemImage: "bolt.fill")
                }
                .buttonStyle(DockButtonStyle(fill: .orange, foreground: .white))
                .disabled(!model.canRequest)
                .help("One smart sentence to say now")

                dockButton("Help", systemImage: "shield.lefthalf.filled", action: model.onHelp,
                           help: "Win the debate: their flaws, your counter-arguments, a question to ask")
                dockButton("Analyze", systemImage: "text.magnifyingglass", action: model.onAnalyze,
                           help: "What the others just said, or the last few minutes")
                dockButton("Check", systemImage: "checklist", action: model.onCheck,
                           help: "What was missed, left unclear or left pending")
            }

            composer
        }
        .readableColumn()
        .padding(12)
        .background(.bar)
    }

    /// Claude wants to use a tool: shown in the dock, whose buttons take the
    /// first click (the answers list's do not), filled rather than tinted.
    private func approvalBar(_ text: String, full: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text)
                .font(.callout)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(full)
                .accessibilityLabel(full)
            HStack(spacing: 8) {
                Button { model.onApprove() } label: { Text("Approve") }
                    .buttonStyle(DockButtonStyle(fill: .accentColor, foreground: .white))
                Button { model.onDeny() } label: { Text("Deny") }
                    .buttonStyle(DockButtonStyle(fill: Color.secondary.opacity(0.16), foreground: .primary))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.orange.opacity(0.5), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    /// The quieter dock actions: same shape as Panic, neutral fill.
    private func dockButton(_ title: String, systemImage: String, action: @escaping () -> Void,
                            help: String) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(DockButtonStyle(fill: Color.secondary.opacity(0.16), foreground: .primary))
        .disabled(!model.canRequest)
        .help(help)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button { model.onWake() } label: {
                HotelBellIcon()
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.secondary.opacity(0.15)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!model.canWake)
            .opacity(model.canWake ? 1 : 0.4)
            .help("Wake Claude: it reacts to the last few minutes")
            .accessibilityLabel("Wake Claude")

            TextField("Ask the assistant…", text: $typed, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(minHeight: 32)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(fieldFocused ? Color.accentColor : Color.secondary.opacity(0.3),
                                      lineWidth: fieldFocused ? 2 : 1)
                )
                // Stays editable while Claude answers: only sending is gated.
                // Return sends; Shift+Return falls through and adds a newline.
                .onKeyPress(.return, phases: .down) { press in
                    guard !press.modifiers.contains(.shift) else { return .ignored }
                    sendTyped()
                    return .handled
                }

            if model.canStop {
                Button { model.onStop() } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(Color.red)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Stop the answer")
                .accessibilityLabel("Stop the answer")
            } else {
                Button { sendTyped() } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(canSendTyped ? Color.accentColor : Color.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSendTyped)
                .help("Send (Return)")
                .accessibilityLabel("Send")
            }
        }
    }
}

/// The dock's two big actions: same shape, filled whatever the window's key state.
private struct DockButtonStyle: ButtonStyle {
    let fill: Color
    let foreground: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(fill)
                    .brightness(configuration.isPressed ? -0.08 : 0)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private extension View {
    /// About 80 characters a line, centred: a wide window must not turn an
    /// answer into 200-character lines, nor stretch the buttons across it.
    func readableColumn() -> some View {
        frame(maxWidth: AssistantView.columnWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
    }
}

/// Claude's answer, with the light Markdown it is asked to use: paragraphs,
/// `- ` and `1. ` lists, **bold** and *italic*. A heading is shown as a bold
/// line. Rendered as it streams, so half-written syntax degrades to text.
///
/// Drawn by an AppKit text view rather than SwiftUI `Text`: SwiftUI's text
/// selection does not work in this scrolling list on macOS, and never spans
/// several paragraphs. Here any part of an answer can be selected and copied.
struct AnswerText: View {
    let text: String
    let large: Bool
    let secondary: Bool
    /// The height the text view reported after laying out at its real width.
    @State private var measured: CGFloat?

    static func plainText(_ text: String) -> String { AnswerTextBody.plainText(text) }

    var body: some View {
        AnswerTextBody(text: text, large: large, secondary: secondary) { height in
            if measured != height { measured = height }
        }
        // The view's own report wins over any estimate: whatever width it
        // ends up with, the frame follows what it actually draws.
        .frame(height: measured)
    }
}

struct AnswerTextBody: NSViewRepresentable {
    let text: String
    /// The latest answer, read mid-sentence: one size up.
    let large: Bool
    let secondary: Bool
    var onHeight: (CGFloat) -> Void = { _ in }

    enum Block: Equatable { case paragraph(String), item(marker: String, String), gap }

    static func blocks(_ text: String) -> [Block] {
        var out: [Block] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if case .gap? = out.last {} else if !out.isEmpty { out.append(.gap) }
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                out.append(.item(marker: "•", String(line.dropFirst(2))))
            } else if let (number, rest) = numbered(line) {
                out.append(.item(marker: "\(number).", rest))
            } else if line.hasPrefix("#") {
                out.append(.paragraph("**" + line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces) + "**"))
            } else {
                out.append(.paragraph(line))
            }
        }
        return out
    }

    /// The answer as plain text for the clipboard: Markdown markers gone,
    /// list bullets and numbers kept so it pastes cleanly anywhere.
    static func plainText(_ text: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return text.components(separatedBy: "\n").map { raw -> String in
            var line = raw
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
                line = String(line.drop(while: { $0 == "#" || $0 == " " }))
            }
            guard let parsed = try? AttributedString(markdown: line, options: options) else { return line }
            return String(parsed.characters)
        }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "12. text" or "3) text" → (12, "text").
    private static func numbered(_ line: String) -> (Int, String)? {
        let digits = line.prefix(while: \.isNumber)
        guard (1...2).contains(digits.count), let number = Int(digits) else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return (number, String(rest.dropFirst(2)))
    }

    /// Inline Markdown → AppKit runs: bold and italic become font traits.
    private static func inline(_ string: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: string, options: options) else {
            return NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        }
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            var runFont = font
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask) }
            if intent.contains(.code) { runFont = .monospacedSystemFont(ofSize: font.pointSize * 0.95, weight: .regular) }
            out.append(NSAttributedString(string: String(parsed[run.range].characters),
                                          attributes: [.font: runFont, .foregroundColor: color]))
        }
        return out
    }

    func attributed() -> NSAttributedString {
        let font = NSFont.preferredFont(forTextStyle: large ? .title3 : .body)
        let color: NSColor = secondary ? .secondaryLabelColor : .labelColor
        let out = NSMutableAttributedString()
        var spaceBefore: CGFloat = 0
        for block in Self.blocks(text) {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 2
            style.paragraphSpacingBefore = out.length == 0 ? 0 : 4 + spaceBefore
            spaceBefore = 0
            let line = NSMutableAttributedString()
            switch block {
            case .gap:
                spaceBefore = 6
                continue
            case .paragraph(let string):
                line.append(Self.inline(string, font: font, color: color))
            case .item(let marker, let string):
                let indent = font.pointSize * 1.4
                style.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                style.headIndent = indent
                style.firstLineHeadIndent = 2
                line.append(NSAttributedString(string: marker + "\t",
                                               attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
                line.append(Self.inline(string, font: font, color: color))
            }
            if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: font])) }
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            out.append(line)
        }
        return out
    }

    func makeNSView(context: Context) -> NSTextView {
        let view = AnswerTextView()
        view.onHeight = onHeight
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        (view as? AnswerTextView)?.onHeight = onHeight
        let string = attributed()
        guard view.textStorage?.isEqual(to: string) != true else { return }
        // Keep a selection the user is making while the answer still streams.
        let selection = view.selectedRanges
        view.textStorage?.setAttributedString(string)
        view.needsLayout = true
        let length = string.length
        view.selectedRanges = selection.compactMap { value -> NSValue? in
            let range = value.rangeValue
            guard range.location <= length else { return nil }
            return NSValue(range: NSRange(location: range.location, length: min(range.length, length - range.location)))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        // A first estimate from a copy at the proposed width; once laid out,
        // the view reports its real height and `AnswerText` pins the frame to it.
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? AssistantView.columnWidth
        let height = proposal.height.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            ?? Self.height(of: attributed(), width: width)
        return CGSize(width: width, height: height)
    }

    private static func height(of string: NSAttributedString, width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(attributedString: string)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return max(ceil(layout.usedRect(for: container).height), 1)
    }
}

/// Selectable on the first click even while the meeting app is active.
final class AnswerTextView: NSTextView {
    var onHeight: (CGFloat) -> Void = { _ in }
    private var reportedHeight: CGFloat = -1

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The height the text takes at the width it is shown at, told to
    /// SwiftUI whenever it changes (new text, new width).
    private func reportHeight() {
        guard bounds.width > 0, let container = textContainer, let layout = layoutManager else { return }
        layout.ensureLayout(for: container)
        let height = max(ceil(layout.usedRect(for: container).height), 1)
        guard height != reportedHeight else { return }
        reportedHeight = height
        let report = onHeight
        DispatchQueue.main.async { report(height) }
    }

    /// The text is always laid out at the width actually shown, whatever a
    /// size query did to the container in between.
    override func layout() {
        if let container = textContainer, container.containerSize.width != bounds.width, bounds.width > 0 {
            container.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        }
        super.layout()
        reportHeight()
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        if let container = textContainer, container.containerSize.width != size.width, size.width > 0 {
            container.containerSize = NSSize(width: size.width, height: .greatestFiniteMagnitude)
        }
        reportHeight()
    }
}

/// Copies one answer; the icon turns into a check for a moment so the click
/// is seen without a toast.
///
/// An AppKit button: the window sits beside a video call and is rarely key,
/// and inside the answers list a SwiftUI button sits under an internal
/// container that refuses the first click, so it only brought the window
/// forward. This one takes the first click.
private struct CopyButton: NSViewRepresentable {
    let text: String

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    final class Button: NSButton {
        var text = ""
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        func show(copied: Bool) {
            image = NSImage(systemSymbolName: copied ? "checkmark" : "doc.on.doc", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
            let font = NSFont.preferredFont(forTextStyle: .caption1)
            attributedTitle = NSAttributedString(string: copied ? "Copied" : "Copy", attributes: [
                .font: font,
                .foregroundColor: copied ? NSColor.systemGreen : NSColor.secondaryLabelColor,
            ])
            contentTintColor = copied ? .systemGreen : .secondaryLabelColor
        }

        @objc func copyText() {
            CopyButton.copy(text)
            show(copied: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.show(copied: false) }
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.isBordered = false
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.target = button
        button.action = #selector(Button.copyText)
        button.toolTip = "Copy this answer"
        button.setAccessibilityLabel("Copy answer")
        button.show(copied: false)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.text = text
    }
}

/// A per-meeting switch on the status line (an access, or the wake word). Off: an outline, quiet.
/// On: filled in blue, drawn rather than tinted so it keeps its colour while
/// the window is not key (it rarely is, beside a video call).
private struct AccessPill: View {
    let title: String
    let systemImage: String
    let isOn: Bool
    let isEnabled: Bool
    let help: String
    let action: () -> Void

    private static let onColor = Color(nsColor: .systemBlue)

    var body: some View {
        // Not `.disabled`: macOS shows no tooltip on a disabled control, and
        // an unavailable pill must say why (e.g. no code folder chosen).
        Button { if isEnabled { action() } } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(.caption.weight(isOn ? .semibold : .regular))
            .foregroundStyle(isOn ? Self.onColor : Color.secondary)
            .padding(.horizontal, 9)
            .frame(height: 22)
            // A fixed height and a radius under half of it: a full capsule
            // stroke left stray vertical marks at both ends.
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isOn ? Self.onColor.opacity(0.16) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isOn ? Self.onColor.opacity(0.55) : Color.secondary.opacity(0.35), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .help(help)
        .animation(.easeOut(duration: 0.15), value: isOn)
        .accessibilityLabel(title)
        .accessibilityValue(isEnabled ? (isOn ? "On" : "Off") : "Unavailable")
        .accessibilityHint(help)
    }
}
