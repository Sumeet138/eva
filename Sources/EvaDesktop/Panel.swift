// Borderless AppKit panels for the click-through overlays. AppKit needs the main thread, so work
// is queued there and the main run loop must be running for anything to appear.
import AppKit

/// Above menus and full-screen apps.
private let overlayLevel = NSWindow.Level(rawValue: 1000)

public func onMain(_ work: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
}

/// Converts a top-left global rectangle to AppKit's bottom-left one.
func flip(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ mainHeight: CGFloat) -> CGRect {
    CGRect(x: CGFloat(x), y: mainHeight - CGFloat(y + h), width: CGFloat(w), height: CGFloat(h))
}

public func appkitRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> CGRect {
    flip(x, y, w, h, CGDisplayBounds(CGMainDisplayID()).size.height)
}

/// A transparent, always-on-top panel that never takes focus and ignores the mouse.
@MainActor
public func newPanel(_ title: String) -> NSPanel {
    // Creates the connection to the window server when nothing else has yet.
    _ = NSApplication.shared
    let panel = NSPanel(
        contentRect: appkitRect(0, 0, 16, 16), styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.title = title
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.ignoresMouseEvents = true
    panel.level = overlayLevel
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.contentView?.wantsLayer = true
    return panel
}

/// Puts a ready-made image on a panel made by `newPanel`.
@MainActor
public func showImage(_ panel: NSPanel, _ frame: CGRect, _ image: CGImage, _ opacity: CGFloat) {
    panel.setFrame(frame, display: false)
    panel.alphaValue = opacity
    panel.contentView?.layer?.contents = image
}

/// A view that paints with Core Graphics, top-left origin, only when asked to.
@MainActor
final class OverlayView: NSView {
    var painter: ((CGContext) -> Void)?

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        painter?(context)
    }
}

@MainActor
func newOverlayPanel(_ title: String) -> (NSPanel, OverlayView) {
    let panel = newPanel(title)
    let view = OverlayView(frame: .zero)
    view.wantsLayer = true
    panel.contentView = view
    return (panel, view)
}

public func escapeDown() -> Bool {
    CGEventSource.keyState(.combinedSessionState, key: 53)
}
