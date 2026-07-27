import AppKit
import SwiftUI

/// Borderless, floating, Spotlight-style panel.
///
/// `NSPanel` (not `NSWindow`) because panels are designed to float above other
/// apps' windows and can become key without becoming main. `canBecomeKey` must be
/// overridden — a `.borderless` window returns false by default, which would leave
/// the text field unable to take first responder.
final class SearchPanel: NSPanel, NSWindowDelegate {

    var onCancel: (() -> Void)?
    var onResignKey: (() -> Void)?

    /// Top-left corner the panel should keep fixed. The panel is driven by an
    /// `NSHostingController`, so its height changes as results appear/disappear;
    /// AppKit would grow it upward from the bottom-left, but Spotlight-style growth
    /// is downward from a fixed top edge.
    private var topLeftAnchor: NSPoint?
    private var anchoring = false

    init(contentViewController: NSViewController) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Config.popupWidth, height: 58),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow

        // Transparent chrome; the SwiftUI view draws its own rounded blurred card.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true

        // Show on whatever Space is active, including over full-screen apps, and
        // don't appear in Mission Control / the window cycle.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        self.contentViewController = contentViewController
        self.delegate = self
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Escape.
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    /// Horizontally centred, top edge in the upper third of whichever screen the
    /// mouse is on — Spotlight's placement.
    func positionOnActiveScreen() {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let x = visible.minX + (visible.width - Config.popupWidth) / 2
        let top = visible.maxY - visible.height * Config.popupVerticalAnchor
        let anchor = NSPoint(x: x.rounded(), y: top.rounded())
        topLeftAnchor = anchor
        setFrameTopLeftPoint(anchor)
    }

    func windowDidResize(_ notification: Notification) {
        guard let anchor = topLeftAnchor, !anchoring else { return }
        guard abs(frame.maxY - anchor.y) > 0.5 || abs(frame.minX - anchor.x) > 0.5 else { return }
        anchoring = true
        setFrameTopLeftPoint(anchor)
        anchoring = false
    }

    /// If the user drags the panel, respect the new position for subsequent resizes.
    func windowDidMove(_ notification: Notification) {
        guard !anchoring, topLeftAnchor != nil, isVisible else { return }
        topLeftAnchor = NSPoint(x: frame.minX, y: frame.maxY)
    }
}
