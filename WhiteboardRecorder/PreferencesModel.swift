import AppKit
import Foundation
import SwiftUI

@MainActor
final class PreferencesModel: ObservableObject {
    @Published var apiKey: String = ""
    @Published var apiBaseURL: String = ""
    @Published var esp32Host: String = ""
    @Published var saveFolder: URL
    @Published var workspaces: [Workspace] = []
    @Published var defaultWorkspaceID: String = ""
    @Published var testResult: String?
    /// Whether the last test passed, so the result can be shown as a verdict
    /// rather than as a sentence the user has to parse.
    @Published var testSucceeded: Bool?
    /// Set by `save()` when the API key couldn't be written to the Keychain
    /// or the API URL was rejected. Both failures are silent otherwise —
    /// this is the one place the user is told why nothing (or only part of
    /// what they typed) was actually persisted.
    @Published var saveError: String?

    // Live assistant (Experimental section).
    @Published var liveAssistantEnabled = false
    @Published var assistantBackend = "local-claude"
    @Published var anthropicKey = ""
    @Published var analysisLanguage = "fr"
    @Published var assistantVocabulary = ""
    @Published var wakeWords = ""
    /// The folder the assistant may read when Code is turned on; nil: none.
    @Published var codeFolder: URL?
    @Published var assistantInstalled = false
    /// Non-nil while the install runs: the fraction of the model downloaded.
    @Published var installProgress: Double?
    @Published var installError: String?
    /// Install/Update is refused while recording (set by the menu bar).
    @Published var isRecording = false
    @Published var skillState: WbMeetingSkill.State = .notInstalled
    @Published var skillError: String?

    private let preferences: Preferences
    private let keychain: KeychainStore
    private let anthropicKeychain = KeychainStore(account: KeychainStore.anthropicAccount)

    init(preferences: Preferences, keychain: KeychainStore) {
        self.preferences = preferences
        self.keychain = keychain
        self.saveFolder = preferences.saveFolder
        reload()
    }

    /// Repopulates every field from the persisted source of truth (Keychain +
    /// Preferences), discarding whatever is currently sitting unsaved in the
    /// fields. Called from `init` and again whenever the window is reopened
    /// after being closed without saving, so a stale edit from a previous
    /// session can never resurface.
    func reload() {
        apiKey = keychain.read() ?? ""
        apiBaseURL = preferences.apiBaseURL.absoluteString
        esp32Host = preferences.esp32Host ?? ""
        saveFolder = preferences.saveFolder
        defaultWorkspaceID = preferences.defaultWorkspaceID ?? ""
        anthropicKey = anthropicKeychain.read() ?? ""
        assistantBackend = preferences.assistantBackend
        analysisLanguage = preferences.analysisLanguage
        assistantVocabulary = preferences.assistantVocabulary
        wakeWords = preferences.wakeWords
        codeFolder = preferences.codeFolder
        assistantInstalled = AssistantInstaller.isInstalled()
        // The switch is only on when there is something to run: a model
        // removed by hand (or a newer version not yet fetched) turns it off.
        liveAssistantEnabled = preferences.liveAssistantEnabled && assistantInstalled
        if installProgress == nil { installError = nil }
        skillState = Self.currentSkillState()
        skillError = nil
        testResult = nil
        testSucceeded = nil
        saveError = nil
    }

    func save() {
        var errors: [String] = []

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty field means "remove the key", not "store an empty
        // string" — writing "" would make `keychain.read()` return a
        // non-nil, unusable value, which every call site that checks for
        // "no key configured" treats differently from "a key is set".
        if trimmedKey.isEmpty {
            keychain.delete()
        } else {
            do {
                try keychain.save(trimmedKey)
            } catch {
                // The key is the app's only credential: a swallowed write
                // failure would leave the user certain they're configured
                // while every recording fails to upload. Say so instead.
                errors.append("The API key could not be saved to the Keychain.")
            }
        }

        let trimmedURL = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedURL.isEmpty {
            // An explicitly cleared field restores the default instead of
            // silently keeping whatever URL was stored before.
            preferences.apiBaseURL = Preferences.defaultAPIBaseURL
            apiBaseURL = Preferences.defaultAPIBaseURL.absoluteString
        } else if let url = Self.validatedAPIBaseURL(trimmedURL) {
            preferences.apiBaseURL = url
        } else {
            // URL(string:) is lenient — "example.com" or "not a url" both
            // parse into a technically-valid but unusable URL. Reject
            // anything without an http(s) scheme and a host instead of
            // silently saving an endpoint the app can never reach, and
            // leave the previously stored value untouched.
            errors.append("Invalid API URL: it must start with http:// or https:// and name a server.")
        }

        preferences.esp32Host = esp32Host
        preferences.saveFolder = saveFolder
        preferences.defaultWorkspaceID = defaultWorkspaceID.isEmpty ? nil : defaultWorkspaceID

        preferences.liveAssistantEnabled = liveAssistantEnabled && assistantInstalled
        preferences.assistantBackend = assistantBackend
        preferences.analysisLanguage = analysisLanguage
        preferences.assistantVocabulary = assistantVocabulary
        preferences.wakeWords = wakeWords
        preferences.codeFolder = codeFolder
        let trimmedAnthropicKey = anthropicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAnthropicKey.isEmpty {
            anthropicKeychain.delete()
        } else {
            do {
                try anthropicKeychain.save(trimmedAnthropicKey)
            } catch {
                errors.append("The Anthropic API key could not be saved to the Keychain.")
            }
        }

        saveError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    private static func validatedAPIBaseURL(_ string: String) -> URL? {
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    func test() async {
        save()
        do {
            let client = WhiteboardClient(baseURL: preferences.apiBaseURL, apiKey: { [keychain] in keychain.read() })
            workspaces = try await client.listWorkspaces()
            testResult = "Key accepted — \(workspaces.count) workspace(s)."
            testSucceeded = true
        } catch let error as APIError {
            testResult = error.message
            testSucceeded = false
        } catch {
            testResult = error.localizedDescription
            testSucceeded = false
        }
    }

    private func makeInstaller() -> AssistantInstaller {
        let url = Self.validatedAPIBaseURL(apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? preferences.apiBaseURL
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return AssistantInstaller(baseURL: url, apiKey: key.isEmpty ? (keychain.read() ?? "") : key)
    }

    /// Only ever run from the Install button: 4.4 GB from the Whiteboard
    /// server plus a Python environment, never fetched behind the user's back.
    /// Keeps running if the window is closed (the model outlives it).
    func installAssistant() {
        guard installProgress == nil, !isRecording else { return }
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || keychain.read() != nil else {
            installError = "Enter your Whiteboard API key first: the model is downloaded from Whiteboard."
            return
        }
        let installer = makeInstaller()
        installError = nil
        installProgress = 0
        Task {
            do {
                try await installer.install { fraction in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.installProgress != nil else { return }
                        self.installProgress = fraction
                    }
                }
                installProgress = nil
                assistantInstalled = installer.isInstalled
            } catch {
                installProgress = nil
                assistantInstalled = installer.isInstalled
                installError = Self.describe(error)
            }
        }
    }

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    private static func currentSkillState() -> WbMeetingSkill.State {
        WbMeetingSkill.state(home: home, transcriptFile: LiveMeetingFile.transcriptURL,
                             assistantFile: LiveMeetingFile.assistantURL)
    }

    /// Install or update the `/wb-meeting` Claude Code skill (only from its button).
    func installSkill() {
        skillError = nil
        do { try WbMeetingSkill.install(home: Self.home, transcriptFile: LiveMeetingFile.transcriptURL,
                                         assistantFile: LiveMeetingFile.assistantURL) }
        catch { skillError = "The skill could not be installed: \(error.localizedDescription)" }
        skillState = Self.currentSkillState()
    }

    func removeSkill() {
        skillError = nil
        do { try WbMeetingSkill.remove(home: Self.home) }
        catch { skillError = "The skill could not be removed: \(error.localizedDescription)" }
        skillState = Self.currentSkillState()
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case let error as AssistantInstallError:
            switch error {
            case let .checksumMismatch(path): return "The download of \(path) was corrupted. Try again."
            case let .unsafePath(path): return "The server listed an unsafe file path (\(path))."
            case let .bundledWorkerMissing(name): return "This copy of the app is missing \(name). Reinstall the app."
            case let .commandFailed(output): return "Setting up Python failed: \(output)"
            case let .insecureURL(url): return "Refusing to download over an insecure connection (\(url))."
            }
        case let error as APIError:
            return error.message
        default:
            return error.localizedDescription
        }
    }

    func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = saveFolder
        if panel.runModal() == .OK, let url = panel.url { saveFolder = url }
    }

    func chooseCodeFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = codeFolder
        if panel.runModal() == .OK, let url = panel.url { codeFolder = url }
    }
}
