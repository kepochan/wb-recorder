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

struct AssistantView: View {
    @ObservedObject var model: AssistantViewModel
    @State private var typed = ""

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
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(model.promptOpen ? "Stop prompt" : "Prompt") { model.onPrompt() }
                    .disabled(!model.canTapPrompt)
                Button("Panic") { model.onPanic() }
                    .disabled(!model.canRequest)
                Button("Analyze") { model.onAnalyze() }
                    .disabled(!model.canRequest)
            }
            .controlSize(.large)
            .padding([.horizontal, .top], 12)

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Type a question for the assistant…", text: $typed, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    // Stays editable while Claude answers: only sending is gated.
                    // Return sends; Shift+Return falls through and adds a newline.
                    .onKeyPress(.return, phases: .down) { press in
                        guard !press.modifiers.contains(.shift) else { return .ignored }
                        sendTyped()
                        return .handled
                    }
                Button("Send") { sendTyped() }
                    .disabled(!canSendTyped)
            }
            .padding([.horizontal, .top], 12)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.status)
                    .font(.caption)
                    .foregroundStyle(model.statusIsError ? Color.red : Color.secondary)
                if let detail = model.detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(model.answers) { answer in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(Self.timeFormat.string(from: answer.time)) · \(answer.action)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let spoken = answer.spoken, !spoken.isEmpty {
                                    Text("“\(spoken)”")
                                        .font(.callout)
                                        .italic()
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                Text(answer.text.isEmpty ? "…" : answer.text)
                                    .foregroundStyle(answer.isNote ? Color.secondary : Color.primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .id(answer.id)
                        }
                    }
                    .padding(12)
                }
                // Newest at the bottom, followed as it streams in.
                .onChange(of: model.answers) { _, answers in
                    guard let last = answers.last else { return }
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
        .frame(minWidth: 320, minHeight: 240)
    }
}
