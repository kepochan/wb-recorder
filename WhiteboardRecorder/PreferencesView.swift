import SwiftUI

struct PreferencesView: View {
    @ObservedObject var model: PreferencesModel
    let onClose: () -> Void
    /// The window is sized to fit once; rows that come and go ask it again.
    var onContentChange: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Preferences").font(.headline)

            Form {
                HStack {
                    SecureField("API key", text: $model.apiKey)
                    Button("Test") { Task { await model.test() } }
                }
                Text("Whiteboard → Settings → API keys. Scopes: recordings:read and recordings:write to upload, plus notes:read so the app can offer the workspace's tags.")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)

                TextField("API URL", text: $model.apiBaseURL)

                // The workspace list only exists once a key has actually been
                // accepted by the server, so the picker stays disabled until
                // then rather than offering an empty choice.
                Picker("Default workspace", selection: $model.defaultWorkspaceID) {
                    Text("—").tag("")
                    ForEach(model.workspaces) { workspace in
                        Text(workspace.name).tag(workspace.id)
                    }
                }
                .disabled(model.workspaces.isEmpty)

                if model.workspaces.isEmpty {
                    Text("Paste your API key and click Test to load your workspaces.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.secondary)
                }

                DisclosureGroup("Advanced") {
                    TextField("Status light server (empty = off)", text: $model.esp32Host)
                }

                HStack {
                    Text("Save folder")
                    Spacer()
                    Text(model.saveFolder.lastPathComponent).foregroundStyle(.secondary)
                    Button("Choose…") { model.chooseSaveFolder() }
                }

                Section {
                    experimental
                } header: {
                    Text("Experimental")
                }
            }
            // Grouped, like System Settings: label and control share one row
            // width, so long labels and help lines wrap instead of pushing the
            // form wider than the window and getting clipped.
            .formStyle(.grouped)

            if let result = model.testResult {
                Label(result, systemImage: model.testSucceeded == true
                      ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(model.testSucceeded == true ? Color.green : Color.red)
            }
            if let error = model.saveError {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Save") {
                    model.save()
                    // A rejected URL or a failed Keychain write must stay
                    // visible so the user can fix it — closing here would
                    // hide the one place that error is shown.
                    if model.saveError == nil {
                        onClose()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        // A fixed size: the grouped form scrolls inside it, so the window
        // never has to guess a height from content that keeps changing.
        .frame(width: 620, height: 760)
        .task { await model.test() }
        .onChange(of: model.installError) { _, _ in onContentChange() }
    }

    /// The live assistant.
    @ViewBuilder private var experimental: some View {
        // Cannot be turned on before the model is installed: there would be
        // nothing to run at the next recording.
        Toggle("Live assistant", isOn: $model.liveAssistantEnabled)
            .disabled(!model.assistantInstalled)
        Text("Uses about 6 GB of memory and most of the GPU while recording. Apple Silicon only.")
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.secondary)

        HStack {
            if let progress = model.installProgress {
                ProgressView(value: progress)
                Text(progress < 1 ? "\(Int(progress * 100)) %" : "Setting up Python…")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
            } else {
                Text(model.assistantInstalled ? "Speech model installed." : "Speech model not installed (4.4 GB).")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(model.assistantInstalled ? "Update" : "Install…") { model.installAssistant() }
                    .disabled(model.isRecording)
                    .help(model.isRecording ? "Not available while recording." : "")
            }
        }
        if let error = model.installError {
            Text(error).font(.caption).foregroundStyle(.red)
        }

        Picker("Answers from", selection: $model.assistantBackend) {
            ForEach(Preferences.assistantBackends, id: \.self) { backend in
                Text(Preferences.assistantBackendName(backend)).tag(backend)
            }
        }
        SecureField("Anthropic API key", text: $model.anthropicKey)
            .disabled(model.assistantBackend != "api")

        Picker("Analysis language", selection: $model.analysisLanguage) {
            ForEach(Preferences.analysisLanguages, id: \.self) { code in
                Text(Preferences.analysisLanguageName(code)).tag(code)
            }
        }

        HStack {
            Text("Use the live meeting from Claude Code: /wb-meeting")
            Spacer()
            if model.skillState == .outdated {
                Button("Remove") { model.removeSkill() }
            }
            Button(model.skillState == .notInstalled ? "Install"
                   : model.skillState == .outdated ? "Update" : "Remove") {
                if model.skillState == .current { model.removeSkill() } else { model.installSkill() }
            }
        }
        Text("Adds a skill to ~/.claude/skills. Works in any Claude Code session while a recording with the live assistant runs.")
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.secondary)
        if let error = model.skillError {
            Text(error).font(.caption).foregroundStyle(.red)
        }

        HStack {
            Text("Code folder")
            Spacer()
            Text(model.codeFolder?.lastPathComponent ?? "None")
                .foregroundStyle(.secondary)
                .help(model.codeFolder?.path ?? "")
            if model.codeFolder != nil {
                Button("Clear") { model.codeFolder = nil }
            }
            Button("Choose…") { model.chooseCodeFolder() }
        }
        Text("The assistant can read this folder when you turn Code on in its window.")
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.secondary)

        TextField("Names to spell right", text: $model.assistantVocabulary, prompt: Text("Keyban, Square 8"))
        Text("Comma-separated. The transcript often mishears names; the assistant is told to spell these exactly. Used from the next recording.")
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.secondary)

        TextField("Wake word", text: $model.wakeWords, prompt: Text("Claude, Clode, Klod"))
        Text("Comma-separated spellings. Saying one makes the assistant react to the last few minutes, like the bell. Empty turns it off. Used from the next recording.")
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.secondary)

        Text("The speech model is a modified version of Voxtral by Mistral AI, licensed under the Apache License 2.0.")
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.secondary)
    }
}
