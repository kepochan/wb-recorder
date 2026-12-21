import Foundation
import Testing
@testable import RecorderCore

private func makePreferences() -> Preferences {
    let suite = UserDefaults(suiteName: "wbr-tests-\(UUID().uuidString)")!
    return Preferences(defaults: suite)
}

@Test func defaultsMatchTheSpec() {
    let preferences = makePreferences()
    #expect(preferences.apiBaseURL.absoluteString == "https://whiteboard-api.kepochan.com")
    #expect(preferences.lastLanguage == "fr")
    #expect(preferences.lastSharingMode == "private")
    #expect(preferences.esp32Host == nil)
    #expect(preferences.saveFolder.path.hasSuffix("/Downloads"))
    #expect(Preferences.languages == ["auto", "fr", "en"])
    #expect(Preferences.sharingModes == ["private", "protected", "open-bar"])
}

@Test func valuesSurviveAWriteAndRead() {
    let preferences = makePreferences()
    preferences.lastWorkspaceID = "uuid-1"
    preferences.lastLanguage = "fr"
    preferences.lastSharingMode = "open-bar"
    preferences.apiBaseURL = URL(string: "http://localhost:3000")!
    preferences.esp32Host = "10.93.1.238"

    #expect(preferences.lastWorkspaceID == "uuid-1")
    #expect(preferences.lastLanguage == "fr")
    #expect(preferences.lastSharingMode == "open-bar")
    #expect(preferences.apiBaseURL.absoluteString == "http://localhost:3000")
    #expect(preferences.esp32Host == "10.93.1.238")
}

@Test func anEmptyEsp32HostMeansDisabled() {
    let preferences = makePreferences()
    preferences.esp32Host = "   "
    #expect(preferences.esp32Host == nil)
}

@Test func theLastWorkspaceWinsOverTheDefaultOne() {
    let preferences = makePreferences()
    preferences.defaultWorkspaceID = "uuid-default"
    #expect(preferences.effectiveWorkspaceID == "uuid-default")
    preferences.lastWorkspaceID = "uuid-last"
    #expect(preferences.effectiveWorkspaceID == "uuid-last")
}

@Test func bothPickersHaveAReadableLabelForEveryRawValue() {
    // The raw values are the contract with the API; these are only ever read.
    for code in Preferences.languages {
        #expect(Preferences.languageName(code) != code)
    }
    for mode in Preferences.sharingModes {
        #expect(Preferences.sharingModeName(mode) != mode)
        #expect(!Preferences.sharingModeHelp(mode).isEmpty)
    }
    #expect(Preferences.languageName("fr") == "French")
    #expect(Preferences.sharingModeName("private") == "Only me")
    #expect(Preferences.sharingModeName("protected") == "Share with team")
    #expect(Preferences.sharingModeName("open-bar") == "Anyone with the link")
    // An unknown value still shows as itself rather than as an empty tab.
    #expect(Preferences.sharingModeName("teams-only") == "teams-only")
}

@Test func aModeFromBeforeTheThreeModesIsConvertedLikeTheServerDoes() {
    // Same table as the backend's `fromLegacySharingMode` (WB #1125): the
    // server now refuses the old tokens with a 400 at `start`.
    #expect(Preferences.currentSharingMode("limited") == "protected")
    #expect(Preferences.currentSharingMode("editable") == "protected")
    #expect(Preferences.currentSharingMode("public") == "private")
    #expect(Preferences.currentSharingMode("teams-only") == "private")
    for mode in Preferences.sharingModes {
        #expect(Preferences.currentSharingMode(mode) == mode)
    }
}

@Test func aRememberedOldModeComesBackConverted() {
    let suite = UserDefaults(suiteName: "wbr-tests-\(UUID().uuidString)")!
    suite.set("editable", forKey: "lastSharingMode")
    #expect(Preferences(defaults: suite).lastSharingMode == "protected")
}

@Test func assistantIsOffByDefault() {
    let preferences = makePreferences()
    #expect(preferences.liveAssistantEnabled == false)
    #expect(preferences.assistantBackend == "local-claude")
    #expect(preferences.analysisLanguage == "fr")
    #expect(Preferences.assistantBackends == ["local-claude", "api"])
    #expect(KeychainStore.anthropicAccount == "anthropic-api-key")

    preferences.liveAssistantEnabled = true
    preferences.assistantBackend = "api"
    preferences.analysisLanguage = "en"
    #expect(preferences.liveAssistantEnabled)
    #expect(preferences.assistantBackend == "api")
    #expect(preferences.analysisLanguage == "en")
}

@Test func anUnknownBackendFallsBackToLocalClaude() {
    let suite = UserDefaults(suiteName: "wbr-tests-\(UUID().uuidString)")!
    suite.set("gpt", forKey: "assistantBackend")
    #expect(Preferences(defaults: suite).assistantBackend == "local-claude")
}

@Test func assistantVocabularyIsSplitOnCommas() {
    let preferences = makePreferences()
    #expect(preferences.assistantVocabulary == "")
    #expect(preferences.assistantVocabularyTerms.isEmpty)
    preferences.assistantVocabulary = " Keyban, Square 8 ,, Kei "
    #expect(preferences.assistantVocabularyTerms == ["Keyban", "Square 8", "Kei"])
}

@Test func codeFolderIsUnsetByDefault() {
    let preferences = makePreferences()
    #expect(preferences.codeFolder == nil)
    preferences.codeFolder = URL(fileURLWithPath: "/Users/someone/work/repo")
    #expect(preferences.codeFolder?.path == "/Users/someone/work/repo")
    preferences.codeFolder = nil
    #expect(preferences.codeFolder == nil)
}

@Test func wakeWordsDefaultAndOff() {
    let preferences = makePreferences()
    #expect(preferences.wakeWords == "Claude, Clode, Klod")
    #expect(preferences.wakeWordVariants == ["Claude", "Clode", "Klod"])
    preferences.wakeWords = ""
    #expect(preferences.wakeWordVariants == [])
    #expect(preferences.wakeWords == "")
}
