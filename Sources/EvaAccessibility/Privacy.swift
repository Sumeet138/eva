// The one place that decides what may leave a window of an app the user excluded in the privacy settings.

import EvaCore
import Foundation

/// What the model reads instead of an excluded window, and why an action on one is refused.
public let excludedWindowNotice =
    "This window belongs to an app the user has excluded in Eva's privacy settings. Eva cannot read it or act in it."

extension WindowInfo {
    public func isExcluded(by apps: [String]) -> Bool {
        isExcludedApp(apps, processName: processName, windowTitle: title)
    }
}

extension UiSnapshot {
    /// The snapshot without anything that belongs to an excluded app. When the window itself is excluded, only its
    /// number and position are left, so that actions on it can still be recognised and refused.
    public func withholding(_ apps: [String]) -> UiSnapshot {
        var out = self
        out.openWindows.removeAll { $0.isExcluded(by: apps) }
        out.browserTabs.removeAll { isExcludedApp(apps, processName: "", windowTitle: $0.title) }
        guard isExcludedWindow || window.isExcluded(by: apps) else { return out }
        out.window = WindowInfo(hwnd: window.hwnd, rect: window.rect, isForeground: window.isForeground)
        out.browserTabs = []
        out.nodes = []
        out.isExcludedWindow = true
        return out
    }
}

/// A window as it is drawn on the screen.
public struct ShownWindow: Equatable, Sendable {
    public var info: WindowInfo
    /// A normal window hides what is behind it. Panels and overlays may be see-through.
    public var isOpaque: Bool

    public init(_ info: WindowInfo, isOpaque: Bool = true) {
        self.info = info
        self.isOpaque = isOpaque
    }
}

/// True when a picture of `area` would show an excluded app. `nil` is the whole screen. `windows` go front to back.
public func showsExcludedApp(_ area: Rect?, _ windows: [ShownWindow], _ apps: [String]) -> Bool {
    for (i, window) in windows.enumerated() where window.info.isExcluded(by: apps) {
        let rect = window.info.rect
        let part = area.map { intersect(rect, $0) } ?? rect
        if part.isEmpty { continue }
        let isHidden = windows[..<i].contains { front in
            let r = front.info.rect
            return front.isOpaque && !front.info.isExcluded(by: apps)
                && r.left <= part.left && r.top <= part.top && r.right >= part.right && r.bottom >= part.bottom
        }
        if !isHidden { return true }
    }
    return false
}

/// The window on top at a point.
public func shownWindow(at x: Int, _ y: Int, _ windows: [ShownWindow]) -> WindowInfo? {
    windows.first { $0.info.rect.containsPoint(x, y) }?.info
}

/// Every window on the screen, front to back. Unlike `enumerateVisibleWindows` this keeps untitled windows and
/// floating panels, because a screenshot shows them too. Menu bar icons are left out.
public func shownWindows() -> [ShownWindow] {
    let own = getpid()
    return ScreenWindow.onScreen().filter { $0.pid != own && $0.rect.width >= 60 && $0.rect.height >= 40 }
        .map { ShownWindow($0.info(isForeground: false), isOpaque: $0.layer == 0) }
}
