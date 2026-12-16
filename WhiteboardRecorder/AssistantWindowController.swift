import AppKit
import SwiftUI

/// A plain window, not a panel: the app is LSUIElement and never the active
/// app during a call, and a panel would hide as soon as the user clicks into
/// the video call. The user parks it on the screen they do not share; its
/// frame is remembered across meetings.
final class AssistantWindowController: NSWindowController {
    init(model: AssistantViewModel) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 460),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered,
                              defer: false)
        window.title = "Assistant"
        window.isReleasedWhenClosed = false
        window.contentView = FirstClickHostingView(rootView: AssistantView(model: model))
        window.setContentSize(NSSize(width: AssistantView.columnWindowWidth, height: 560))
        // Restores the saved position and height when there are some;
        // otherwise centres it once.
        if !window.setFrameUsingName("AssistantWindow") {
            window.center()
        }
        window.setFrameAutosaveName("AssistantWindow")
        super.init(window: window)
    }

    /// Each meeting starts with the window as wide as the answers' column:
    /// wider only adds empty margins. Position and height stay as saved.
    private func fitWidthToColumn() {
        guard let window else { return }
        var content = window.contentRect(forFrameRect: window.frame)
        guard content.width != AssistantView.columnWindowWidth else { return }
        content.size.width = AssistantView.columnWindowWidth
        let frame = window.frameRect(forContentRect: content)
        window.setFrame(frame, display: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Brought to the front without activating the app, so the meeting app
    /// (and the configuration window that opens with the recording) keep focus.
    func present() {
        if window?.isVisible != true { fitWidthToColumn() }
        window?.orderFrontRegardless()
    }
}

/// The window sits beside a video call, so the app is almost never active when
/// a button is pressed. Without this the first click only activates the app
/// and Panic needs a second one.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
