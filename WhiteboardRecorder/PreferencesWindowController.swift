import AppKit
import SwiftUI

final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    private let model: PreferencesModel

    /// Fired once when the window closes, then cleared so a later open — which
    /// reuses this very controller — cannot inherit it.
    private var onClose: (() -> Void)?

    init(preferences: Preferences, keychain: KeychainStore) {
        let model = PreferencesModel(preferences: preferences, keychain: keychain)
        self.model = model
        let window = PreferencesPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 420),
                                      styleMask: [.titled, .closable, .nonactivatingPanel],
                                      backing: .buffered,
                                      defer: false)
        window.title = "Whiteboard Recorder — Preferences"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        // The window must be told its size: assigning `contentViewController`
        // does not resize it, and a window narrower than the content clips it
        // on both sides rather than compressing it.
        let content = NSHostingController(rootView: PreferencesView(model: model, onClose: { [weak self] in
            self?.close()
        }, onContentChange: { [weak self] in
            self?.fitToContent()
        }))
        window.contentViewController = content
        window.setContentSize(content.view.fittingSize)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `MenuBarController` reuses a single controller instance across opens
    /// (so an already-open window is simply refocused rather than rebuilt).
    /// That reuse means the underlying `PreferencesModel` — and whatever an
    /// abandoned, never-saved edit left in it — would otherwise still be
    /// sitting there the next time the window is shown. Reloading from the
    /// persisted Keychain/Preferences state whenever the window isn't
    /// currently visible closes that gap, while leaving an already-visible
    /// window (a second click while it's open) untouched so it doesn't wipe
    /// an edit in progress.
    func show(onClose: (() -> Void)? = nil) {
        self.onClose = onClose
        if window?.isVisible != true {
            model.reload()
        }
        // A menu bar app may not make itself active on recent macOS (asking
        // for it, even as a regular app, is refused while another app is in
        // front), so the window used to come up inactive and only scrolled
        // after a first click. A non-activating panel can become the key
        // window without the app being activated: scroll wheel and keyboard
        // work straight away, like Spotlight.
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if let window { window.makeFirstResponder(window.contentView) }
    }

    /// Install/Update rewrites the worker and its Python environment: not
    /// while a recording may be running them.
    func setRecording(_ recording: Bool) {
        model.isRecording = recording
    }

    /// SwiftUI lays out on the next turn, hence the hop.
    private func fitToContent() {
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.window, let view = window.contentViewController?.view else { return }
            window.setContentSize(view.fittingSize)
        }
    }

    func windowWillClose(_ notification: Notification) {
        let callback = onClose
        onClose = nil
        callback?()
    }
}

/// Key without activating the app (see `show`). A panel normally hides when
/// the app deactivates and only takes key focus "if needed": neither suits a
/// settings window.
private final class PreferencesPanel: NSPanel {
    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask,
                  backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isFloatingPanel = false
        level = .normal
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
