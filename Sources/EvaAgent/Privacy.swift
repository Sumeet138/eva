// Everything the agent sees passes through here, so nothing of an excluded app gets into a prompt, a trace, the
// memory or a tool result. The rules themselves are in `EvaAccessibility/Privacy.swift`.

import EvaAccessibility
import EvaCore
import EvaDesktop

private let refusedCapture = EvaError(
    "Blocked: a picture of this area would show an app the user has excluded in Eva's privacy settings.")

/// Throws when a picture of `scope` would show an excluded app.
private func checkCapture(_ scope: ScreenshotScope, front: Int, _ windows: [ShownWindow], _ apps: [String]) throws {
    let frontWindow = windows.first { $0.info.hwnd == front }?.info
    let area: Rect?
    switch scope {
    case .screen: area = nil
    // Without a usable window in front, the whole screen is captured.
    case .window: area = frontWindow.flatMap { $0.rect.isEmpty ? nil : $0.rect }
    case let .region(left, top, width, height):
        area = Rect(left: left, top: top, right: left + max(width, 1), bottom: top + max(height, 1))
    }
    if frontWindow?.isExcluded(by: apps) == true || showsExcludedApp(area, windows, apps) { throw refusedCapture }
}

/// Takes a picture. Looks at the windows before and after, because one can open in between.
private func capturing<T>(
    _ scope: ScreenshotScope, _ apps: [String], front: () -> Int, windows: () -> [ShownWindow], _ body: () throws -> T
) throws -> T {
    if apps.isEmpty { return try body() }
    try checkCapture(scope, front: front(), windows(), apps)
    let picture = try body()
    try checkCapture(scope, front: front(), windows(), apps)
    return picture
}

extension HarnessDesktop {
    /// The same desktop without the windows of excluded apps.
    func withholding(_ apps: [String]) -> HarnessDesktop {
        var out = self
        out.snapshotForeground = { [snapshotForeground] in try await snapshotForeground($0).withholding(apps) }
        out.snapshotWindow = { [snapshotWindow] in try await snapshotWindow($0, $1).withholding(apps) }
        out.listWindows = { [listWindows] in try await listWindows().filter { !$0.isExcluded(by: apps) } }
        out.queryControls = { [queryControls, foreground, shownWindows] hwnd, roles, nameHint, limit in
            let isExcluded = try await offload {
                let hwnd = hwnd == 0 ? foreground() : hwnd
                return shownWindows().contains { $0.info.hwnd == hwnd && $0.info.isExcluded(by: apps) }
            }
            return isExcluded ? [] : try await queryControls(hwnd, roles, nameHint, limit)
        }
        out.screenshot = { [screenshot, foreground, shownWindows] resolution, scope, badges in
            try capturing(scope, apps, front: foreground, windows: shownWindows) {
                try screenshot(resolution, scope, badges)
            }
        }
        out.rawFrame = { [rawFrame, foreground, shownWindows] in
            try capturing(.window, apps, front: foreground, windows: shownWindows, rawFrame)
        }
        return out
    }
}

/// What the tools read from the desktop. Tests replace it.
struct ScreenReader: Sendable {
    var snapshot: @Sendable (_ maxNodes: Int) async throws -> UiSnapshot
    var listWindows: @Sendable () async throws -> [WindowInfo]
    var listTabs: @Sendable (_ hwnd: Int) async throws -> [BrowserTab]
    var front: @Sendable () async throws -> WindowInfo
    /// Blocks.
    var shownWindows: @Sendable () -> [ShownWindow]
    /// Tiny brightness picture that tells when the screen changed. It is never stored or sent. Blocks.
    var lumaFrame: @Sendable (_ hwnd: Int?, _ region: ScreenArea?) -> LumaFrame?
    /// The control that has the keyboard. `nil` when macOS does not tell.
    var focused: @Sendable () async -> UiNode? = { nil }

    static func live(_ uia: UiaEngine) -> ScreenReader {
        ScreenReader(
            snapshot: { try await uia.snapshotForeground(maxNodes: $0) }, listWindows: { try await uia.listWindows() },
            listTabs: { try await uia.listBrowserTabs(hwnd: $0) }, front: { try await uia.foregroundWindowInfo() },
            shownWindows: { EvaAccessibility.shownWindows() }, lumaFrame: { try? captureCvRegion($0, $1) },
            focused: { (try? await uia.queryFocused()) ?? nil })
    }

    /// `front` and `shownWindows` still tell about excluded apps: they are only for the checks below.
    func withholding(_ apps: [String]) -> ScreenReader {
        var out = self
        out.snapshot = { [snapshot] in try await snapshot($0).withholding(apps) }
        out.listWindows = { [listWindows] in try await listWindows().filter { !$0.isExcluded(by: apps) } }
        out.listTabs = { [listTabs] in
            try await listTabs($0).filter { !isExcludedApp(apps, processName: $0.processName, windowTitle: $0.title) }
        }
        return out
    }

    /// Blocks.
    func capture<T>(_ scope: ScreenshotScope, front: Int, _ apps: [String], _ body: () throws -> T) throws -> T {
        try capturing(scope, apps, front: { front }, windows: shownWindows, body)
    }
}

/// Tools that read, or send input to, the window in front.
private let windowTools: Set<String> = [
    "click", "type_text", "toggle", "select", "expand", "hotkey", "escape", "press", "press_key", "keypress", "key",
    "scroll", "drag", "hold_key", "relative_move", "drag_drop", "draw_strokes", "clipboard_read", "snippet",
    "screenshot", "show_numbers", "click_number",
]

/// Why `tool` may not run because of the privacy settings, or `nil`. `seen` is the window the step was planned for
/// and `front` the one that has the keyboard now.
func exclusionRefusal(
    _ tool: String, _ args: JSONValue, seen: UiSnapshot?, front: WindowInfo?, _ shown: [ShownWindow], _ apps: [String]
) -> String? {
    func text(_ keys: String...) -> String { keys.lazy.compactMap { args[$0]?.stringValue }.first?.trimmed() ?? "" }
    func names(_ target: String) -> Bool { isExcludedApp(apps, processName: target, windowTitle: "") }
    if apps.isEmpty { return nil }
    let isExcludedInFront = seen?.isExcludedWindow == true || seen?.window.isExcluded(by: apps) == true
        || front?.isExcluded(by: apps) == true

    let isRefused: Bool
    switch tool {
    case "open_app": isRefused = names(text("app"))
    case "switch_tab": isRefused = names(text("target", "query", "title", "tab")) || names(text("fallback_app", "app"))
    case "window_control", "focus_window":
        isRefused = text("title").isEmpty ? isExcludedInFront : names(text("title"))
    // These bring their own window to the front first. The picture itself is checked when it is taken.
    case "snippet" where !text("window").isEmpty: isRefused = names(text("window"))
    case "clipboard_write", "clipboard_copy_files": isRefused = args["paste"]?.boolValue == true && isExcludedInFront
    case "drag_drop" where names(text("to_window")): isRefused = true
    default: isRefused = windowTools.contains(tool) && isExcludedInFront
    }
    // A point can also lie on another window than the one in front.
    let hitsExcluded = ["click", "scroll", "hotkey", "drag", "drag_drop"].contains(tool)
        && [("x", "y"), ("from_x", "from_y"), ("to_x", "to_y")].contains { x, y in
            guard let x = args[x]?.intValue, let y = args[y]?.intValue else { return false }
            return shownWindow(at: x, y, shown)?.isExcluded(by: apps) == true
        }
    guard isRefused || hitsExcluded else { return nil }
    return "Blocked: \(tool) was not run. \(excludedWindowNotice) Continue in another app or tell the user."
}
