import AppKit
import SwiftUI

final class ConfigurationWindowController: NSWindowController {
    private let model: ConfigurationModel
    private var content: NSHostingController<ConfigurationView>?

    /// The upload this window shows, once OK has handed the recording over.
    private(set) var uploadID: UUID?

    /// What the user typed, confirmed or not: a quit names the rescued
    /// assistant answers with it.
    var typedTitle: String { model.title.trimmingCharacters(in: .whitespacesAndNewlines) }

    func track(uploadID: UUID) {
        self.uploadID = uploadID
        model.uploadID = uploadID
        fitToContent()
    }

    init(startedAt: Date,
         preferences: Preferences,
         client: WhiteboardClient,
         uploads: UploadCoordinator,
         systemAudioAvailable: Bool,
         deviceWatchArmed: Bool,
         hasAssistantExchanges: Bool,
         onConfirm: @escaping (RecordingConfiguration, _ saveAssistantNote: Bool) -> Void,
         onCancel: @escaping () -> Void,
         onSaveCopy: @escaping (String) -> Void) {
        let model = ConfigurationModel(startedAt: startedAt, preferences: preferences,
                                       client: client, systemAudioAvailable: systemAudioAvailable,
                                       deviceWatchArmed: deviceWatchArmed,
                                       hasAssistantExchanges: hasAssistantExchanges)
        self.model = model

        // No close button: OK and Annuler are the only ways out.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 460),
                              styleMask: [.titled],
                              backing: .buffered,
                              defer: false)
        window.title = "Whiteboard Recorder"
        window.isReleasedWhenClosed = false
        super.init(window: window)

        // `contentViewController` — not `contentView` — so the window takes its
        // height from the content. Pinned at 460 points it could clip the
        // OK/Annuler row once both warning banners and a few tag chips were on
        // screen, and that row is the only way out of a window with no close
        // button, while a recording is running.
        let content = NSHostingController(rootView: ConfigurationView(
            model: model,
            uploads: uploads,
            onConfirm: { [weak self] in
                let configuration = model.makeConfiguration()
                model.phase = .uploading
                self?.fitToContent()
                onConfirm(configuration, model.hasAssistantExchanges && model.saveAssistantNote)
            },
            onCancel: { [weak self] in
                onCancel()
                self?.close()
            },
            onClose: { [weak self] in
                self?.close()
            },
            onSaveCopy: {
                onSaveCopy(model.title)
            }
        ))
        self.content = content
        window.contentViewController = content
        // Assigning the controller does not resize the window; without this the
        // window keeps the contentRect above and clips whatever exceeds it.
        window.setContentSize(content.view.fittingSize)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Called once the upload succeeded, so the window can say so instead of
    /// vanishing and leaving the user guessing.
    func showUploadSucceeded() {
        model.phase = .sent
        fitToContent()
    }

    /// Each screen of this window is a different height; without resizing on
    /// the way through, the window keeps the form's size and clips whatever
    /// comes after it. SwiftUI lays out on the next turn, hence the hop.
    func fitToContent() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, let content = self.content else { return }
            window.setContentSize(content.view.fittingSize)
        }
    }

    func focus() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
