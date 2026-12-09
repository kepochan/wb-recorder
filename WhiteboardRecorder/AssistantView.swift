import SwiftUI

@MainActor final class AssistantViewModel: ObservableObject {
    struct Answer: Identifiable, Equatable {
        let id = UUID()
        let time: Date
        let action: String
        var text: String
        /// A local message ("Nothing from the others yet"), not Claude's answer.
        let isNote: Bool
        /// What the user said, for a Prompt: it goes into the private note.
        var spoken: String? = nil
    }

    @Published var status = ""
    @Published var detail: String?
    @Published var statusIsError = false
    /// Loading, starting Claude or waiting for an answer: the status light pulses.
    @Published var isBusy = false
    @Published var answers: [Answer] = []
    @Published var promptOpen = false
    @Published var canRequest = false
    @Published var canTapPrompt = false

    var onPrompt: () -> Void = {}
    var onPanic: () -> Void = {}
    var onAnalyze: () -> Void = {}
    /// True when the request went out: only then does the view clear the field.
    var onTyped: (String) -> Bool = { _ in false }

    /// Answers are kept for the meeting only.
    func reset() {
        status = ""
        detail = nil
        statusIsError = false
        isBusy = false
        answers = []
        promptOpen = false
        canRequest = false
        canTapPrompt = false
    }

    func appendText(_ text: String, to id: UUID) {
        guard let index = answers.firstIndex(where: { $0.id == id }) else { return }
        answers[index].text += text
    }

    func text(of id: UUID) -> String {
        answers.first(where: { $0.id == id })?.text ?? ""
    }
}

/// Read at a glance on a second screen, mid-meeting: the newest answer sits
/// just above the controls, in full contrast; older ones step back. Every
/// control lives in one dock at the bottom, so the eye and the pointer go to
/// a single place.
struct AssistantView: View {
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

    private enum Light { case error, recording, busy, ready, idle }

    private var light: Light {
        if model.statusIsError { return .error }
        if model.promptOpen { return .recording }
        if model.isBusy { return .busy }
        if model.canRequest { return .ready }
        return .idle
    }

    private var lightColor: Color {
        switch light {
        case .error, .recording: return .red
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
                .opacity(light == .busy || light == .recording ? 0.35 : 1)
                .animation(light == .busy || light == .recording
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
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Answers

    private var answers: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.answers.isEmpty {
                    emptyState
                } else {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(model.answers) { answer in
                            entry(answer, isLatest: answer.id == model.answers.last?.id)
                                .id(answer.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                }
            }
            .defaultScrollAnchor(.bottom)
            // Newest at the bottom, followed as it streams in.
            .onChange(of: model.answers) { _, answers in
                guard let last = answers.last else { return }
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func entry(_ answer: AssistantViewModel.Answer, isLatest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(Self.timeFormat.string(from: answer.time)) · \(answer.action)")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            if let spoken = answer.spoken, !spoken.isEmpty {
                Text(spoken)
                    .font(.callout)
                    .italic()
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(answer.text.isEmpty ? "…" : answer.text)
                // The latest answer is the one read mid-sentence: larger, full contrast.
                .font(isLatest ? .title3 : .body)
                .foregroundStyle(answer.isNote || !isLatest ? Color.secondary : Color.primary)
                .lineSpacing(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            hint("Panic", "one sentence you can say right now.")
            hint("Analyze", "what the others just said, or the last few minutes.")
            hint("Mic", "speak your question, click again when done.")
            hint("Field", "type a question; Shift-Return for a new line.")
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hint(_ name: String, _ text: String) -> some View {
        (Text(name).fontWeight(.semibold).foregroundColor(.primary)
         + Text(" — \(text)").foregroundColor(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Dock

    private var dock: some View {
        VStack(spacing: 10) {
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

                Button { model.onAnalyze() } label: {
                    Label("Analyze", systemImage: "text.magnifyingglass")
                }
                .buttonStyle(DockButtonStyle(fill: Color.secondary.opacity(0.16), foreground: .primary))
                .disabled(!model.canRequest)
                .help("What the others just said, or the last few minutes")
            }

            composer
        }
        .padding(12)
        .background(.bar)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button { model.onPrompt() } label: {
                Image(systemName: model.promptOpen ? "stop.circle.fill" : "mic.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(model.promptOpen ? Color.white : Color.primary)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(model.promptOpen ? Color.red : Color.secondary.opacity(0.15)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!model.canTapPrompt)
            .opacity(model.canTapPrompt ? 1 : 0.4)
            .help(model.promptOpen ? "Finish your spoken prompt" : "Speak a prompt, click again when done")
            .accessibilityLabel(model.promptOpen ? "Finish spoken prompt" : "Speak a prompt")

            TextField(model.promptOpen ? "Listening… click the mic when done" : "Ask the assistant…",
                      text: $typed, axis: .vertical)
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
