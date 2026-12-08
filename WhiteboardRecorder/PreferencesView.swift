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
                    Text("Experimental").font(.headline).padding(.top, 8)
                }
            }

            if let result = model.testResult {
                Label(result, systemImage: model.testSucceeded == true
                      ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.caption)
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
        // minWidth, not width: a hard width clamps the content to a size
        // smaller than it needs and clips it on both sides.
        .frame(minWidth: 480)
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
            .foregroundStyle(.secondary)

        HStack {
            if let progress = model.installProgress {
                ProgressView(value: progress)
                Text(progress < 1 ? "\(Int(progress * 100)) %" : "Setting up Python…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(model.assistantInstalled ? "Speech model installed." : "Speech model not installed (4.4 GB).")
                    .font(.caption)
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

        Text("The speech model is a modified version of Voxtral by Mistral AI, licensed under the Apache License 2.0.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
