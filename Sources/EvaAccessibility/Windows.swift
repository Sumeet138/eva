import ApplicationServices
import EvaCore

// `hwnd` is a CGWindowID and every coordinate is a global point with a top-left origin.

struct ScreenWindow {
    var id: Int
    var pid: pid_t
    var layer: Int
    var owner: String
    var title: String
    var rect: Rect

    func info(isForeground: Bool) -> WindowInfo {
        // Window titles need Screen Recording access. The app name is the best substitute.
        WindowInfo(
            hwnd: id, title: title.isEmpty ? owner : title, processName: owner, rect: rect, isForeground: isForeground)
    }

    init?(_ w: [String: CFTypeRef]) {
        if let alpha = w["kCGWindowAlpha"].flatMap(AX.asDouble), alpha <= 0.01 { return nil }
        guard let bounds = w["kCGWindowBounds"] as? [String: CFTypeRef] else { return nil }
        func side(_ key: String) -> Int? { bounds[key].flatMap(AX.asDouble).map(AX.pixel) }
        guard let x = side("X"), let y = side("Y"), let width = side("Width"), let height = side("Height"),
              let id = w["kCGWindowNumber"].flatMap(AX.asInt),
              let pid = w["kCGWindowOwnerPID"].flatMap(AX.asInt)
        else { return nil }
        self.id = id
        self.pid = pid_t(truncatingIfNeeded: pid)
        layer = w["kCGWindowLayer"].flatMap(AX.asInt) ?? 0
        owner = w["kCGWindowOwnerName"].flatMap(AX.asText) ?? ""
        title = w["kCGWindowName"].flatMap(AX.asText) ?? ""
        rect = Rect(left: x, top: y, right: x + width, bottom: y + height)
    }

    /// Normal, floating and modal windows. Excludes the Dock, menu bar and other system layers.
    var isAppLayer: Bool { (0...8).contains(layer) }

    /// Front to back.
    private static func list(_ option: CGWindowListOption, relativeTo id: CGWindowID) -> [ScreenWindow] {
        (CGWindowListCopyWindowInfo(option, id) as? [[String: CFTypeRef]] ?? []).compactMap(ScreenWindow.init)
    }

    static func onScreen() -> [ScreenWindow] { list([.optionOnScreenOnly, .excludeDesktopElements], relativeTo: 0) }

    static func find(_ id: Int) -> ScreenWindow? {
        guard let number = CGWindowID(exactly: id), number != 0 else { return nil }
        return list(.optionIncludingWindow, relativeTo: number).first { $0.id == id }
    }

    /// The window that receives keyboard input, with its element when accessibility reports one.
    static func foreground() -> (ScreenWindow, AXUIElement?)? {
        let windows = onScreen().filter(\.isAppLayer)
        guard let pid = AX.focusedAppPid() ?? windows.first(where: { $0.layer == 0 })?.pid else { return nil }
        let app = AX.app(pid)
        let focused = AX.element(app, "AXFocusedWindow") ?? AX.element(app, "AXMainWindow")
        let id = focused.flatMap(AX.windowId)
        guard var win = windows.first(where: { $0.id == id })
            ?? windows.first(where: { $0.pid == pid && $0.rect.width > 40 })
        else { return nil }
        let element = id == win.id ? focused : nil
        if let title = element.flatMap({ AX.text($0, "AXTitle") }) { win.title = title }
        return (win, element)
    }

    /// `nil` is the foreground window.
    static func target(_ hwnd: Int?) -> (ScreenWindow, AXUIElement?)? {
        guard let hwnd else { return foreground() }
        return find(hwnd).map { ($0, $0.element) }
    }

    var element: AXUIElement? { AX.elements(AX.app(pid), "AXWindows").first { AX.windowId($0) == id } }
}

/// The window that receives keyboard input. `nil` when the front app has no window.
public func foregroundWindow() -> WindowInfo? { ScreenWindow.foreground()?.0.info(isForeground: true) }

/// Accessibility element of a window, for focus, move and close actions.
public func windowElement(_ hwnd: Int) -> AXUIElement? { ScreenWindow.find(hwnd)?.element }

public func windowInfo(_ hwnd: Int) -> WindowInfo? { ScreenWindow.find(hwnd)?.info(isForeground: false) }

public func windowPid(_ hwnd: Int) -> pid_t? { ScreenWindow.find(hwnd)?.pid }

/// The topmost app window or open menu at a point, ignoring our own overlays.
public func windowAt(_ x: Int, _ y: Int) -> (window: Int, pid: pid_t)? {
    let popupMenuLayer = 101
    let own = getpid()
    return ScreenWindow.onScreen().first { w in
        w.pid != own && (w.isAppLayer || w.layer == popupMenuLayer)
            && x >= w.rect.left && x < w.rect.right && y >= w.rect.top && y < w.rect.bottom
    }.map { ($0.id, $0.pid) }
}

/// On-screen windows, front to back. Minimized windows are absent: launching their app restores them.
public func enumerateVisibleWindows() -> [WindowInfo] {
    let front = ScreenWindow.foreground()?.0.id
    let own = getpid()
    var seen = Set<pid_t>()
    return ScreenWindow.onScreen().filter { w in
        w.pid != own && w.isAppLayer && w.rect.width >= 60 && w.rect.height >= 40
            // Apps keep untitled helper windows. Show only the first window without a title.
            && (seen.insert(w.pid).inserted || !w.title.isEmpty)
    }
    .map { $0.info(isForeground: $0.id == front) }
    .filter { !isSelfWindow($0) }
}
