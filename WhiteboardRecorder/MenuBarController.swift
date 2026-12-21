import AppKit
import AVFoundation
import Combine
import Network
import os
import UniformTypeIdentifiers

@MainActor final class MenuBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let contextMenu = NSMenu()

    let preferences = Preferences()
    private let keychain = KeychainStore()
    /// Concrete, not `AudioCapture`: the live assistant hands it a ring.
    let capture = CoreAudioCapture()
    let flow = RecordingFlow()

    var configurationWindow: ConfigurationWindowController?
    private var preferencesWindow: PreferencesWindowController?
    var currentFileURL: URL?
    var startedAt: Date?

    /// Every recording confirmed in the configuration window is handed to this
    /// queue and sent in the background, one at a time. The queue lives on
    /// disk, so a quit or a crash only pauses it, and the icon is free for the
    /// next meeting as soon as the window says OK.
    private(set) lazy var uploads: UploadCoordinator = makeUploads()
    private let notifications = UploadNotifications()
    private let pathMonitor = NWPathMonitor()
    private var activityObserver: AnyCancellable?
    /// Experimental; with the switch off it only keeps the capture's ring nil.
    private(set) lazy var assistant = AssistantCoordinator(
        preferences: preferences, capture: capture)
    /// The stopped recording's assistant exchanges, until the configuration
    /// window confirms (they travel with the upload) or discards it.
    var finishedExchanges: [AssistantExchange] = []
    /// Creates the private assistant notes once their meeting is uploaded.
    /// Built after the sandbox migration (`startAssistantNotes`), callbacks
    /// set before its first `resume()`.
    private lazy var assistantNotes: AssistantNotePublisher = makeAssistantNotes()
    /// Retry a paused assistant-note queue on wake and on a slow timer.
    private var wakeObserver: NSObjectProtocol?
    private var assistantNotesRetryTimer: Timer?

    private var client: WhiteboardClient {
        WhiteboardClient(baseURL: preferences.apiBaseURL, apiKey: { [keychain] in keychain.read() })
    }

    override init() {
        super.init()
        refreshIcon()
        statusItem.button?.target = self
        statusItem.button?.action = #selector(handleClick)
        // On release, not on press: the context menu was popped up from inside
        // the button's mouse-down, so the button was still tracking the mouse
        // under the menu and kept swallowing events after it closed — the
        // Preferences window it opened could not scroll, nor take a click,
        // until one click released it.
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        buildMenu()
    }

    // MARK: - Menu

    private static let preferencesTitle = "Preferences…"

    /// The elapsed-time line the spec asks for *in addition to* the preferences. It
    /// carries no action, which is what keeps `autoenablesItems` from enabling
    /// it: it reads as a status line, not as a button. Overwriting the title of
    /// the preferences item instead used to hide the preferences behind the
    /// duration and leave its action live.
    private let durationItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let durationSeparator = NSMenuItem.separator()
    /// Same idea as the duration line: a status line with no action, plus
    /// "Resume upload" while the queue is paused.
    private let uploadStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let resumeUploadItem = NSMenuItem(title: "Resume upload", action: #selector(resumeUpload), keyEquivalent: "")
    private let stopUploadItem = NSMenuItem(title: "Stop upload…", action: #selector(stopPausedUpload), keyEquivalent: "")
    private let uploadSeparator = NSMenuItem.separator()
    /// Brings the assistant window back if it was closed mid-meeting.
    private let showAssistantItem = NSMenuItem(title: "Show Assistant", action: #selector(showAssistant), keyEquivalent: "")

    private func buildMenu() {
        durationItem.isHidden = true
        durationSeparator.isHidden = true
        contextMenu.addItem(durationItem)
        showAssistantItem.target = self
        showAssistantItem.isHidden = true
        contextMenu.addItem(showAssistantItem)
        contextMenu.addItem(durationSeparator)
        uploadStatusItem.isHidden = true
        resumeUploadItem.isHidden = true
        stopUploadItem.isHidden = true
        uploadSeparator.isHidden = true
        resumeUploadItem.target = self
        stopUploadItem.target = self
        contextMenu.addItem(uploadStatusItem)
        contextMenu.addItem(resumeUploadItem)
        contextMenu.addItem(stopUploadItem)
        contextMenu.addItem(uploadSeparator)
        let preferencesItem = NSMenuItem(title: Self.preferencesTitle, action: #selector(showPreferences), keyEquivalent: ",")
        preferencesItem.target = self
        contextMenu.addItem(preferencesItem)
        contextMenu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        contextMenu.addItem(quit)
    }

    @objc private func handleClick() {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp || event?.type == .rightMouseDown
            || ((event?.type == .leftMouseUp || event?.type == .leftMouseDown)
                && event?.modifierFlags.contains(.control) == true)

        if isRightClick {
            showMenu()
            return
        }

        // The key and microphone checks only make sense for the click that
        // starts a new recording. Gating every click on them meant that
        // revoking either while a recording was running swallowed the click
        // that should have stopped it: capture kept running, the icon stayed
        // `.recording`, and only a relaunch recovered. Stopping (or focusing
        // the configuration window, or a no-op while uploading/failed) must
        // always reach the flow.
        guard case .idle = flow.state else {
            apply(flow.handle(.iconClicked))
            return
        }

        guard keychain.read() != nil else {
            showPreferences()
            return
        }

        requestMicrophoneAccess { [weak self] granted in
            guard let self else { return }
            guard granted else { self.showMicrophoneAlert(); return }
            self.apply(self.flow.handle(.iconClicked))
        }
    }

    private func showMenu() {
        guard let button = statusItem.button else { return }
        if case let .recording(startedAt) = flow.state {
            let elapsed = Int(Date().timeIntervalSince(startedAt))
            durationItem.title = String(format: "Recording — %02d:%02d", elapsed / 60, elapsed % 60)
            durationItem.isHidden = false
            durationSeparator.isHidden = false
            showAssistantItem.isHidden = !assistant.isActive
        } else {
            durationItem.isHidden = true
            durationSeparator.isHidden = true
            showAssistantItem.isHidden = true
        }
        let waiting = uploads.waitingCount > 0 ? " (+\(uploads.waitingCount) waiting)" : ""
        switch uploads.activity {
        case .idle:
            uploadStatusItem.isHidden = true
            resumeUploadItem.isHidden = true
            stopUploadItem.isHidden = true
            uploadSeparator.isHidden = true
        case let .uploading(_, title, sent, total):
            let percent = total > 0 ? Int(sent * 100 / total) : 0
            uploadStatusItem.title = "Uploading “\(title)” — \(percent)%\(waiting)"
            uploadStatusItem.isHidden = false
            resumeUploadItem.isHidden = true
            stopUploadItem.isHidden = true
            uploadSeparator.isHidden = false
        case let .paused(_, title, _):
            uploadStatusItem.title = "Upload paused — “\(title)”\(waiting)"
            uploadStatusItem.isHidden = false
            resumeUploadItem.isHidden = false
            stopUploadItem.isHidden = false
            uploadSeparator.isHidden = false
        }
        contextMenu.popUp(positioning: nil,
                          at: NSPoint(x: button.bounds.midX, y: button.bounds.minY),
                          in: button)
    }

    // MARK: - Effects

    func apply(_ effects: [RecordingEffect]) {
        for effect in effects {
            switch effect {
            case .startCapture:
                do {
                    assistant.prepareForCapture()
                    let started = try capture.start()
                    startedAt = started
                    assistant.captureStarted(at: started)
                } catch {
                    assistant.captureFailedToStart()
                    showAlert(title: "Cannot record", message: message(for: error))
                    apply(flow.handle(.configurationCancelled))
                    // `.startCapture` is always the first of the four effects
                    // `(.idle, .iconClicked)` returns; the other three
                    // (setIcon(.recording), setESP32Recording(true),
                    // showConfigurationWindow) all assume the capture actually
                    // started. The line above has already unwound the flow back
                    // to `.idle`, so running them now would show a recording
                    // icon, a red light and an open configuration window while
                    // the flow itself is idle — wedged until relaunch. Returning
                    // here instead of falling through to them keeps icon and
                    // flow in sync.
                    return
                }

            case .stopCapture:
                // The capture is stopped first and on its own; the assistant
                // only learns of it afterwards, whichever way it went (and
                // before the failure alert below, which is modal).
                do {
                    currentFileURL = try capture.stop()
                    assistant.recordingStopped()
                    // Before the window opens: it offers the note only when
                    // the assistant answered during this recording.
                    finishedExchanges = assistant.takeExchanges()
                } catch {
                    assistant.recordingStopped()
                    // No upload follows a failed capture, so no note either:
                    // the answers go beside the audio, in the save folder.
                    let exchanges = assistant.takeExchanges()
                    finishedExchanges = []
                    // stop() throws when the recording is not trustworthy. The
                    // error may still carry a partial file, which is kept as the
                    // current file so the user can rescue it via "Enregistrer…";
                    // the failure goes to the capture-failure alert.
                    currentFileURL = partialFileURL(for: error)
                    let message = "The recording could not be finalised: \(message(for: error))"
                    // There is nothing worth configuring, so the remaining
                    // effects — including opening the configuration window —
                    // must not run. The alert lets the partial file be saved.
                    apply(flow.handle(.captureFailed(message)))
                    // Named like the partial file the failure alert will move there.
                    let audio = preferences.saveFolder.appendingPathComponent("\(suggestedFileName()).m4a")
                    let saved = saveExchanges(exchanges, title: "Meeting", startedAt: startedAt ?? Date(), beside: audio)
                    presentFailure(saved.map { message + "\n\n" + $0 } ?? message)
                    return
                }

            case .discardFile:
                if let url = currentFileURL { try? FileManager.default.removeItem(at: url) }
                currentFileURL = nil
                finishedExchanges = []

            case .moveFileToSaveFolder:
                moveCurrentFileToSaveFolder()

            case let .enqueueUpload(configuration):
                enqueueUpload(configuration)

            case let .showConfigurationWindow(startedAt):
                showConfigurationWindow(startedAt: startedAt)

            case .focusConfigurationWindow:
                configurationWindow?.focus()

            case .setIcon:
                // What the flow alone would show; the queue may still be
                // sending an earlier meeting, which `refreshIcon` accounts for.
                refreshIcon()

            case let .setESP32Recording(isRecording):
                let display = ESP32Display(host: preferences.esp32Host)
                Task { await display.setRecording(isRecording) }
            }
        }
    }

    private func showConfigurationWindow(startedAt: Date) {
        configurationWindow?.close()
        let controller = ConfigurationWindowController(
            startedAt: startedAt,
            preferences: preferences,
            client: client,
            uploads: uploads,
            systemAudioAvailable: capture.isSystemAudioAvailable,
            deviceWatchArmed: capture.isDeviceWatchArmed,
            hasAssistantExchanges: !finishedExchanges.isEmpty,
            onConfirm: { [weak self] configuration, saveAssistantNote in
                guard let self else { return }
                if !saveAssistantNote { self.finishedExchanges = [] }
                self.apply(self.flow.handle(.configurationConfirmed(configuration)))
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.apply(self.flow.handle(.configurationCancelled))
            },
            onSaveCopy: { [weak self] title in
                self?.saveCopyOfCurrentFile(named: title)
            }
        )
        configurationWindow = controller
        controller.focus()
    }

    private func enqueueUpload(_ configuration: RecordingConfiguration) {
        let exchanges = finishedExchanges
        finishedExchanges = []
        guard let fileURL = currentFileURL else {
            configurationWindow?.close()
            uploadNotQueued(configuration, exchanges: exchanges, message: APIError.fileMissing.message)
            return
        }
        do {
            let id = try uploads.enqueue(fileURL: fileURL, configuration: configuration,
                                         assistantExchanges: exchanges.isEmpty ? nil : exchanges)
            // The queue owns the file now; the next recording gets its own.
            currentFileURL = nil
            notifications.requestAuthorizationIfNeeded()
            configurationWindow?.track(uploadID: id)
        } catch {
            configurationWindow?.close()
            uploadNotQueued(configuration, exchanges: exchanges,
                            message: (error as? APIError)?.message ?? error.localizedDescription)
        }
    }

    /// No upload will carry the exchanges to a note: they go to the save
    /// folder, named like the meeting's audio would be, and the alert says where.
    private func uploadNotQueued(_ configuration: RecordingConfiguration, exchanges: [AssistantExchange],
                                 message: String) {
        let audio = preferences.saveFolder.appendingPathComponent(
            "\(fileNameSlug(for: configuration.title, at: configuration.recordedAt)).m4a")
        let saved = saveExchanges(exchanges, title: configuration.title,
                                  startedAt: configuration.recordedAt, beside: audio)
        showAlert(title: "Upload failed", message: saved.map { message + "\n\n" + $0 } ?? message)
    }

    private func makeUploads() -> UploadCoordinator {
        let coordinator = UploadCoordinator(
            store: PendingUploadStore(),
            directory: RecordingStorage.directory,
            makeUploader: { [unowned self] in ChunkedUploader(client: self.client) })
        coordinator.notify = { [notifications] title, body in
            notifications.post(title: title, body: body)
        }
        coordinator.onCompleted = { [weak self] upload, recording in
            guard let self else { return }
            // The meeting is uploaded whatever happens to its assistant note.
            if let exchanges = upload.assistantExchanges, !exchanges.isEmpty {
                self.assistantNotes.enqueue(PendingAssistantNote(
                    workspaceID: upload.configuration.workspaceID,
                    title: upload.configuration.title,
                    startedAt: upload.configuration.recordedAt,
                    meetingSlug: recording?.noteSlug,
                    exchanges: exchanges))
                self.assistantNotes.resume()
            }
            guard self.configurationWindow?.uploadID == upload.id else { return }
            self.configurationWindow?.showUploadSucceeded()
        }
        coordinator.onFailed = { [weak self] upload, failure in
            // Out of the coordinator's call before a modal alert takes over.
            DispatchQueue.main.async { self?.uploadFailed(upload, failure) }
        }
        // `$activity` fires before the value changes; the hop reads the new one.
        activityObserver = coordinator.$activity.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.refreshIcon()
                // Waiting, uploading and paused are not the same height.
                self?.configurationWindow?.fitToContent()
            }
        }
        return coordinator
    }

    // MARK: - Assistant notes

    /// Called once at launch, after the sandbox migration: sends the notes an
    /// earlier run left unsent.
    func startAssistantNotes() {
        assistantNotes.resume()
        // A paused queue (a 5xx blip, an outage) must not wait for the next
        // launch or upload: it is retried on wake, when the network comes
        // back (`resumePendingUploads`), and every 15 minutes while it holds notes.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.assistantNotes.resume() }
        }
        let timer = Timer(timeInterval: 15 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.assistantNotes.hasPending else { return }
                self.assistantNotes.resume()
            }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        assistantNotesRetryTimer = timer
    }

    private func makeAssistantNotes() -> AssistantNotePublisher {
        // The key is read per request, as for uploads.
        let publisher = AssistantNotePublisher(client: client)
        // All three before the first `resume()`: a warning found while loading
        // the queue (a corrupt file copied aside) is said there.
        let log = Self.assistantNoteLog
        publisher.onPublished = { slug in
            log.notice("Assistant note created: \(slug, privacy: .public)")
        }
        // Nothing lost: the note goes out tagged "meeting" only. A banner is enough.
        publisher.onMissingTag = { [weak self] message in
            log.notice("\(message, privacy: .public)")
            DispatchQueue.main.async {
                self?.notifications.requestAuthorizationIfNeeded()
                self?.notifications.post(title: "Assistant note", body: message)
            }
        }
        // Everything else is about notes that could be lost: an alert, not a
        // banner that may never show.
        publisher.onWarning = { [weak self] message in
            log.error("\(message, privacy: .public)")
            DispatchQueue.main.async {
                self?.showAlert(title: "Assistant note", message: message)
            }
        }
        publisher.onRefused = { [weak self] note, markdown, reason in
            log.error("Assistant note for \(note.title, privacy: .public) refused: \(reason, privacy: .public)")
            DispatchQueue.main.async {
                self?.assistantNoteRefused(note, markdown: markdown, reason: reason)
            }
        }
        return publisher
    }

    /// The note has left the queue: this alert is the last place its answers
    /// exist, so it stays until they are saved or knowingly discarded.
    private func assistantNoteRefused(_ note: PendingAssistantNote, markdown: String, reason: String) {
        while true {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "The assistant note could not be created: \(reason)"
            alert.informativeText = "The assistant's answers from “\(note.title)” can be saved as a Markdown file in \(saveFolderDisplayName)."
            alert.addButton(withTitle: "Save as Markdown…")
            alert.addButton(withTitle: "Discard")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }

            let destination = AssistantNote.markdownFileURL(in: preferences.saveFolder, title: note.title)
            do {
                try FileManager.default.createDirectory(at: preferences.saveFolder, withIntermediateDirectories: true)
                // withoutOverwriting: a file that appeared since the name was picked is left alone.
                try Data(markdown.utf8).write(to: destination, options: .withoutOverwriting)
                showAlert(title: "Assistant note saved",
                          message: "Saved in \(saveFolderDisplayName) as:\n\n\(destination.lastPathComponent)")
                return
            } catch {
                showAlert(title: "Could not save",
                          message: "The assistant note could not be written (\(error.localizedDescription)).")
            }
        }
    }

    private func uploadFailed(_ upload: PendingUpload, _ failure: UploadCoordinator.Failure) {
        if configurationWindow?.uploadID == upload.id { configurationWindow?.close() }
        presentUploadFailure(upload, failure)
    }

    /// Called once at launch, after the sweep: picks up the uploads an earlier
    /// run left unfinished, and starts listening for the network to come back.
    func resumePendingUploads() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            DispatchQueue.main.async {
                self?.uploads.networkChanged(isAvailable: available)
                // A note paused on an outage goes as soon as it can.
                if available { self?.assistantNotes.resume() }
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))

        let lost = uploads.resumeAfterLaunch()
        guard !lost.isEmpty else { return }
        // Their answers will never reach a note: they go to the save folder,
        // named like the meeting's audio would have been.
        let saved = lost.compactMap { upload -> String? in
            guard let exchanges = upload.assistantExchanges else { return nil }
            let audio = preferences.saveFolder.appendingPathComponent(
                "\(fileNameSlug(for: upload.configuration.title, at: upload.configuration.recordedAt)).m4a")
            return saveExchanges(exchanges, title: upload.configuration.title,
                                 startedAt: upload.configuration.recordedAt, beside: audio)
        }
        let titles = lost.map(\.configuration.title).joined(separator: "\n")
        let message = "These recordings were waiting to be uploaded, but their audio file is gone:\n\n\(titles)"
        showAlert(title: "Uploads dropped",
                  message: ([message] + saved).joined(separator: "\n\n"))
    }

    // MARK: - Helpers

    private var isRecording: Bool {
        if case .recording = flow.state { return true }
        return false
    }

    /// The flow knows whether a meeting is being recorded or configured; the
    /// queue knows whether an earlier one is still on its way. Recording wins.
    private func refreshIcon() {
        let state: IconState
        switch flow.state {
        case .recording: state = .recording
        case .configuring: state = .uploading
        case .idle, .failed: state = uploads.activity == .idle ? .idle : .uploading
        }
        statusItem.button?.image = StatusIcon.image(for: state)
        preferencesWindow?.setRecording(isRecording)
    }

    private func requestMicrophoneAccess(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    private func showMicrophoneAlert() {
        let alert = NSAlert()
        alert.messageText = "Microphone access required"
        alert.informativeText = "Allow Whiteboard Recorder in System Settings → Privacy & Security → Microphone."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// The partial file a failed `stop()` may still have left on disk, or nil
    /// when the error carries none (or is not a `CaptureError` at all).
    func partialFileURL(for error: Error) -> URL? {
        guard let captureError = error as? CaptureError else { return nil }
        switch captureError {
        case let .writeFailed(_, partialFile), let .deviceChanged(partialFile), let .nothingCaptured(partialFile):
            return partialFile.isEmpty ? nil : URL(fileURLWithPath: partialFile)
        case .noInputDevice, .aggregateDeviceFailed, .notRecording:
            return nil
        }
    }

    /// `CaptureError` carries no user-facing text of its own; this maps it (and
    /// any other error) to a plain French explanation.
    private func message(for error: Error) -> String {
        guard let captureError = error as? CaptureError else { return error.localizedDescription }
        switch captureError {
        case .noInputDevice:
            return "No microphone was found."
        case .aggregateDeviceFailed:
            return "The audio device could not be set up."
        case .notRecording:
            return "No capture was running."
        case let .writeFailed(reason, _):
            return "Writing the audio file failed (\(reason))."
        case .deviceChanged:
            return "The audio device changed during the capture."
        case .nothingCaptured:
            return "No sound was captured."
        }
    }

    @objc private func showPreferences() {
        presentPreferences()
    }

    @objc private func showAssistant() {
        assistant.showWindow()
    }

    @objc private func resumeUpload() {
        uploads.resume()
    }

    @objc private func stopPausedUpload() {
        uploads.stopPaused()
    }

    /// `onClose` fires once, when the window goes away. The 401 path uses it to
    /// bring the failure alert back with a "Retry" that can now work.
    func presentPreferences(onClose: (() -> Void)? = nil) {
        let controller = preferencesWindow ?? PreferencesWindowController(preferences: preferences, keychain: keychain)
        preferencesWindow = controller
        controller.setRecording(isRecording)
        controller.show(onClose: onClose)
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
