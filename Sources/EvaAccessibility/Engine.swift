import EvaCore
import Foundation

public struct UiaActionResult: Sendable {
    public var usedPattern: Bool
    public var message: String
    public var center: (x: Int, y: Int)?

    public init(usedPattern: Bool, message: String, center: (x: Int, y: Int)? = nil) {
        self.usedPattern = usedPattern
        self.message = message
        self.center = center
    }
}

/// Runs every accessibility call on one serial worker queue, so a hung app never blocks the caller.
/// Share one instance.
public final class UiaEngine: Sendable {
    private let queue = DispatchQueue(label: "eva-uia-worker", qos: .userInitiated)
    /// Only touched on `queue`.
    private let backend = Backend()

    private init() {}

    public static func start() -> UiaEngine { UiaEngine() }

    /// A call that times out or is cancelled stops waiting, but its work still finishes on the worker.
    func run<T>(
        _ op: String, limitMs: Int, _ body: @escaping @Sendable (Backend) throws -> T
    ) async throws -> T {
        let reply = Reply<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard reply.attach(continuation) else { return }
                queue.async { [backend] in reply.finish(Result { try body(backend) }) }
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(limitMs)) {
                    reply.finish(.failure(EvaError("UIA \(op) timed out after \(limitMs)ms")))
                }
            }
        } onCancel: {
            reply.finish(.failure(CancellationError()))
        }
    }

    /// Every later read leaves the windows of these apps out, also for the screen-change watcher.
    public func setExcludedApps(_ apps: [String]) {
        queue.async { [backend] in backend.excludedApps = apps }
    }

    /// Read short text rows including scrolled history without exposing offscreen click targets.
    public func readTextRows(_ elementId: String) async throws -> [String] {
        try await run("read_text_rows", limitMs: 2500) { try $0.readTextRows(elementId) }
    }

    /// The control that has keyboard focus, in any app.
    public func queryFocused() async throws -> UiNode? {
        try await run("query_focused", limitMs: 1200) { try $0.queryFocused() }
    }

    /// Targeted role query (e.g. `["edit", "combo", "btn"]` + optional name hint).
    /// Finds message composers, dialogs, and primary buttons even when a huge list sidebar
    /// exceeds the default snapshot budget.
    public func queryControls(hwnd: Int, roles: [String], nameHint: String?, limit: Int) async throws -> [UiNode] {
        try await run("query_controls", limitMs: 2500) {
            try $0.queryControls(hwnd: hwnd, roles: roles, nameHint: nameHint, limit: limit)
        }
    }

    /// Visible controls intersecting `region`, sorted smallest-area first so Eva Lens resolves
    /// the exact button/control under a user's circle or point.
    public func queryRegion(hwnd: Int, region: Rect, limit: Int) async throws -> [UiNode] {
        try await run("query_region", limitMs: 2500) {
            try $0.queryRegion(hwnd: hwnd, region: region, limit: limit)
        }
    }

    /// Expands direct/descendant controls under an ambiguous element before falling back to a screenshot.
    public func expandSubtree(_ elementId: String, limit: Int) async throws -> [UiNode] {
        try await run("expand_subtree", limitMs: 2000) { try $0.expandSubtree(elementId, limit: limit) }
    }

    public func snapshotForeground(maxNodes: Int) async throws -> UiSnapshot {
        try await captureForeground(maxNodes: maxNodes, observeOnly: false)
    }

    // Watcher snapshots must never replace the agent's ID -> element bindings.
    func captureForeground(maxNodes: Int, observeOnly: Bool) async throws -> UiSnapshot {
        try await run("snapshot_foreground", limitMs: 4500) {
            try $0.snapshot(hwnd: nil, maxNodes: maxNodes, observeOnly: observeOnly)
        }
    }

    public func snapshotWindow(hwnd: Int, maxNodes: Int) async throws -> UiSnapshot {
        try await run("snapshot_window", limitMs: 4500) {
            try $0.snapshot(hwnd: hwnd, maxNodes: maxNodes, observeOnly: false)
        }
    }

    public func listWindows() async throws -> [WindowInfo] {
        try await run("list_windows", limitMs: 3000) { _ in enumerateVisibleWindows() }
    }

    public func listBrowserTabs(hwnd: Int) async throws -> [BrowserTab] {
        try await run("list_browser_tabs", limitMs: 2500) { try $0.listBrowserTabs(hwnd: hwnd) }
    }

    public func activateBrowserTab(hwnd: Int, queries: [String]) async throws -> BrowserTab? {
        try await run("activate_browser_tab", limitMs: 2500) {
            try $0.activateBrowserTab(hwnd: hwnd, queries: queries)
        }
    }

    public func invoke(_ elementId: String) async throws -> UiaActionResult {
        try await run("invoke", limitMs: 2500) { try $0.invoke(elementId) }
    }

    public func setValue(_ elementId: String, _ value: String) async throws -> UiaActionResult {
        try await run("set_value", limitMs: 2500) { try $0.setValue(elementId, value) }
    }

    public func toggle(_ elementId: String) async throws -> UiaActionResult {
        try await run("toggle", limitMs: 2500) { try $0.toggle(elementId) }
    }

    public func select(_ elementId: String) async throws -> UiaActionResult {
        try await run("select", limitMs: 2500) { try $0.select(elementId) }
    }

    public func expand(_ elementId: String, _ expand: Bool) async throws -> UiaActionResult {
        try await run("expand", limitMs: 2500) { try $0.expand(elementId, expand) }
    }

    public func focus(_ elementId: String) async throws -> UiaActionResult {
        try await run("focus", limitMs: 2500) { try $0.focus(elementId) }
    }

    public func scroll(_ elementId: String, direction: String) async throws -> UiaActionResult {
        try await run("scroll", limitMs: 2500) { try $0.scroll(elementId, direction: direction) }
    }

    /// Re-reads the live accessibility properties of `elementId` immediately before clicking so
    /// moving lists, role swaps, or morphed destructive labels abort with `staleTarget`.
    public func verifyTarget(
        _ elementId: String, expectedRole: String, expectedName: String, expectedRect: Rect
    ) async throws -> TargetVerification {
        try await run("verify_target", limitMs: 1200) {
            $0.verifyTarget(
                elementId, expectedRole: expectedRole, expectedName: expectedName, expectedRect: expectedRect)
        }
    }

    /// Lightweight foreground window identity check (for privacy exclusions & focus guards).
    public func foregroundWindowInfo() async throws -> WindowInfo {
        try await run("foreground_window_info", limitMs: 1000) { _ in foregroundWindow() ?? WindowInfo() }
    }
}

/// Hands the first result to one waiting continuation and drops the rest.
private final class Reply<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var early: Result<T, Error>?

    /// False when the call was cancelled before it started.
    func attach(_ c: CheckedContinuation<T, Error>) -> Bool {
        let done = lock.withLock { () -> Result<T, Error>? in
            if early == nil { continuation = c }
            return early
        }
        if let done { c.resume(with: done) }
        return done == nil
    }

    func finish(_ result: Result<T, Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<T, Error>? in
            if early == nil { early = result }
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }
}

// MARK: Budget rules

/// Shares the node budget fairly, so long sidebars never crowd out the controls that matter.
struct NodeFilter {
    private struct TextSpot: Hashable { var name: String, x: Int, y: Int }

    private let maxListItems: Int
    private let generalCap: Int
    private let controlCap: Int
    private var itemCount = 0
    private var repeatedButtons: [String: Int] = [:]
    private var repeatedTexts: [TextSpot: Int] = [:]

    init(maxNodes: Int) {
        let reserveForCompose = min(max(maxNodes / 6, 10), 16)
        let reserveForControls = min(maxNodes / 5, 20)
        maxListItems = max(maxNodes / 4, 16)
        generalCap = max(maxNodes - reserveForControls - reserveForCompose, 0)
        controlCap = max(maxNodes - reserveForCompose, 0)
    }

    mutating func admit(_ node: UiNode, _ nodes: [UiNode]) -> Bool {
        let role = node.role
        let isDocument = isDocumentOrDownloadNode(node)
        let isComposeOrPrimary = node.hasFocus || isDocument || ["edit", "combo", "doc"].contains(role)
            || (role == "btn" && isPrimaryActionName(node.name))
        let isHighPriority = isComposeOrPrimary || ["btn", "link", "chk", "rad", "slider"].contains(role)

        // Reserve the final slots for focused/compose/download/primary controls so browser
        // chrome NEVER crowds out downloadable document links, Download buttons, or composers!
        if nodes.count >= controlCap && !isComposeOrPrimary { return false }
        if nodes.count >= generalCap && !isHighPriority { return false }

        // Drop completely unnamed non-focused chrome buttons (e.g. YouTube `btn ""`) unless
        // they carry an automation id or value!
        if role == "btn" && !node.hasFocus && node.name.isEmpty && node.automationId.isEmpty && node.value == nil {
            return false
        }

        let (cx, cy) = node.center
        // Deduplicate co-located duplicate web links/buttons/tabs at the exact same pixel
        // (e.g. YouTube renders every sidebar link twice at the identical `(x, y)`!).
        if ["link", "btn", "tab", "menu"].contains(role) && !node.hasFocus && !node.name.isEmpty {
            let isDuplicate = nodes.suffix(8).contains { prev in
                prev.role == role && prev.name == node.name
                    && abs(prev.center.x - cx) <= 8 && abs(prev.center.y - cy) <= 8
            }
            if isDuplicate { return false }
        }

        // Cap repetitive identical chrome noise buttons ("Snooze thread" x 7, "Action menu" x 8),
        // while NEVER truncating legitimate multi-row Download / Save / Export / Open buttons!
        if role == "btn" && !node.hasFocus && !node.name.isEmpty {
            let maxRepeat = isPrimaryActionName(node.name) || isDocument ? 12 : 2
            repeatedButtons[node.name, default: 0] += 1
            if repeatedButtons[node.name]! > maxRepeat { return false }
        }

        // Cap repetitive list/grid `item` rows so sidebars leave room for the active conversation/page
        if role == "item" && !node.hasFocus {
            if node.name.isEmpty || itemCount >= maxListItems { return false }
            // Deduplicate WhatsApp/Web stacked duplicate items sharing the same name within 28px
            let isDuplicate = nodes.suffix(6).contains { prev in
                prev.role == "item" && prev.name.startsWith(node.name)
                    && abs(cx - prev.center.x) < 80 && abs(cy - prev.center.y) < 32
            }
            if isDuplicate { return false }
            itemCount += 1
        }

        // Cap repetitive identical static `text` nodes (e.g. Chess.com's 45 stacked SVG
        // "1.00" nodes at the same coordinate) so they never starve the node budget!
        if role == "text" && !node.name.isEmpty && !node.hasFocus {
            let spot = TextSpot(name: node.name, x: cx, y: cy)
            repeatedTexts[spot, default: 0] += 1
            if repeatedTexts[spot]! > 2 { return false }
            if let prev = nodes.last, prev.isInteractive, prev.name == node.name { return false }
        }
        return true
    }
}

/// Prunes unnamed wrappers that would only cost the model tokens.
func isWorthShowing(_ node: UiNode) -> Bool {
    let role = node.role
    let isUnnamed = node.name.isEmpty
    // Aggressively prune noisy React/Chromium wrapper divs (`group "" [inv]`, `pane ""`, etc.)
    // that have no human-readable name/value, even if they advertise a press action!
    if ["pane", "group", "win", "toolbar", "custom"].contains(role) && node.value == nil && !node.hasFocus {
        if isUnnamed { return false }
        if node.actions.isEmpty && node.name.utf8.count < 4 { return false }
    }
    if role == "link" && isUnnamed && !node.hasFocus { return false }
    if role == "text" && isUnnamed && node.value == nil { return false }
    // Keep large unnamed canvas/board `img` containers (e.g. Chess.com 8x8 board `arrows` SVG)
    // so dynamic grid/canvas calculators can read their exact screen bounding box!
    if role == "img" && isUnnamed && node.actions.isEmpty && (node.rect.width < 260 || node.rect.height < 260) {
        return false
    }
    return !(isUnnamed && node.automationId.isEmpty && node.value == nil && node.actions.isEmpty)
}

func isPrimaryActionName(_ name: String) -> Bool {
    let low = name.trimmed().asciiLowercased()
    return [
        "send", "submit", "post", "reply", "comment", "compose", "search", "message", "save",
        "apply", "confirm", "continue", "play", "pause", "like", "share", "new ",
        "download", "export", "open", "view", "attachment", "file",
    ].contains { low.containsText($0) }
}

/// Identifies visible links, buttons, or list items representing downloadable files or documents
/// so heavy browser chrome never crowds them out of the accessibility snapshot.
func isDocumentOrDownloadNode(_ node: UiNode) -> Bool {
    guard ["link", "btn", "item", "menu"].contains(node.role) else { return false }
    let name = node.name.trimmed().asciiLowercased()
    let value = (node.value ?? "").trimmed().asciiLowercased()
    let extensions = [
        ".pdf", ".docx", ".doc", ".xlsx", ".xls", ".pptx", ".ppt", ".csv", ".zip", ".tar", ".gz",
        ".7z", ".rar", ".txt", ".rtf", ".odt", ".epub",
    ]
    if extensions.contains(where: { name.containsText($0) || value.containsText($0) }) { return true }
    return [
        "download", "export", "attachment", "document", "report", "invoice", "syllabus", "slides",
        "worksheet", "handbook", "manual", "paper", "chapter",
    ].contains { name.containsText($0) }
}

func rectIntersectsViewport(_ rect: Rect, _ win: Rect) -> Bool {
    if win.isEmpty { return true }
    let margin = 24
    return rect.right >= win.left - margin && rect.left <= win.right + margin
        && rect.bottom >= win.top - margin && rect.top <= win.bottom + margin
}

// MARK: Processes and windows

/// Returns true for 3D viewport apps that do not expose an accessibility tree
/// and would otherwise block a snapshot for seconds during rendering.
public func isZeroUiaGpuProcess(_ processName: String) -> Bool {
    let p = processName.asciiLowercased()
    return ["blender", "unity", "godot", "unrealeditor"].contains { p.containsText($0) }
}

/// Returns true for desktop web browsers whose open tabs can be enumerated and switched.
public func isBrowserProcess(_ processName: String) -> Bool {
    // Names are whole app names here, so match exactly: "Obsidian" contains "dia".
    [
        "dia", "google chrome", "google chrome canary", "chromium", "microsoft edge", "arc",
        "brave browser", "firefox", "opera", "vivaldi", "zen", "safari", "orion",
    ].contains(processName.trimmed().asciiLowercased())
}

/// 0 (no match) to 100 (exact title).
public func scoreBrowserTabMatch(_ tabTitle: String, _ queries: [String]) -> Int {
    let title = tabTitle.trimmed().asciiLowercased()
    if title.isEmpty { return 0 }
    return queries.reduce(0) { best, raw in
        let q = raw.trimmed().asciiLowercased()
        if q.utf8.count < 2 { return best }
        if title == q { return 100 }
        if title.startsWith(q) || title.endsWith(q) { return max(best, 88) }
        if title.containsText(q) { return max(best, 74) }
        let words = q.unicodeScalars.split { !$0.isAlphanumeric }.map { String($0) }.filter { $0.utf8.count >= 2 }
        return !words.isEmpty && words.allSatisfy { title.containsText($0) } ? max(best, 60) : best
    }
}

public func isSelfProcess(_ processName: String) -> Bool {
    ["eva.exe", "eva"].contains(processName.trimmed().asciiLowercased())
}

/// Returns true for any window belonging to Eva itself (companion window, Dynamic Notch, ghost cursor,
/// or annotation overlay) so the agent NEVER targets or focuses itself.
public func isSelfWindow(_ info: WindowInfo) -> Bool {
    isSelfProcess(info.processName) || [
        "eva", "eva cursor", "eva dynamic notch", "eva annotations", "eva screen annotations", "eva lens",
    ].contains(info.title.trimmed().asciiLowercased())
}
