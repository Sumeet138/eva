import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

public struct ExecutedAction: Sendable {
    public var tool: String
    public var summary: String
    public var output: String
    public var durationMs: UInt64
    public var newSnapshot: UiSnapshot?
    public var attachedImage: ChatImage?
    public var abortedByUser: Bool

    public init(
        tool: String, summary: String, output: String, durationMs: UInt64, newSnapshot: UiSnapshot? = nil,
        attachedImage: ChatImage? = nil, abortedByUser: Bool = false
    ) {
        self.tool = tool
        self.summary = summary
        self.output = output
        self.durationMs = durationMs
        self.newSnapshot = newSnapshot
        self.attachedImage = attachedImage
        self.abortedByUser = abortedByUser
    }
}

public struct ToolExecutor: @unchecked Sendable {
    public var uia: UiaEngine
    public var cursor: CursorAnimator?
    public var apps: AppCatalog
    public var memory: MemoryStore
    public var uiaSignal: UiaChangeSignal?
    public var numbers = NumberOverlayStore()
    var input = GuardedInput.live
    /// Replaces what the tools see. Only tests set it.
    var reader: ScreenReader?

    public init(uia: UiaEngine, cursor: CursorAnimator?, apps: AppCatalog, memory: MemoryStore = MemoryStore()) {
        self.uia = uia
        self.cursor = cursor
        self.apps = apps
        self.memory = memory
    }

    public func withUiaSignal(_ signal: UiaChangeSignal) -> ToolExecutor {
        var out = self
        out.uiaSignal = signal
        return out
    }

    public func execute(
        _ tool: String, _ args: JSONValue, lastSnap: UiSnapshot?, cfg: AppConfig
    ) async throws -> ExecutedAction {
        try await executeObserved(tool, args, lastSnap: lastSnap, cfg: cfg, observeAfter: true, cancelHub: nil)
    }

    /// Cancelling the task stops the action before its next step.
    func executeObserved(
        _ tool: String, _ args: JSONValue, lastSnap: UiSnapshot?, cfg: AppConfig, observeAfter: Bool,
        cancelHub: SteeringHub?
    ) async throws -> ExecutedAction {
        uia.setExcludedApps(cfg.excludedApps)
        return try await ToolRun(self, tool, args, lastSnap, cfg, observeAfter, cancelHub).run()
    }

    public func focusHwnd(_ hwnd: Int) throws { try input.window(hwnd, .focus) }

    /// Searches all open desktop browser windows (Dia/Arc/Chrome/Edge/Brave/Firefox) for an
    /// already-open tab matching `query`, known site aliases, or remembered `MemoryStore` tab titles.
    /// Direct tab-title & active-window-title matches ALWAYS take priority over memory-recalled aliases.
    /// If found, focuses/restores that browser window and activates that exact tab
    /// without opening a duplicate tab!
    fileprivate func tryActivateExistingTab(
        _ query: String, _ urlHint: String?, _ screen: ScreenReader
    ) async throws -> (window: WindowInfo, tab: BrowserTab)? {
        let (direct, remembered) = tabSearchCandidates(query, urlHint)
        if direct.isEmpty && remembered.isEmpty { return nil }
        guard let all = try? await screen.listWindows() else { return nil }
        let browsers = all.filter { isBrowserProcess($0.processName) }
        // Check foreground browser window first
        let wins = browsers.filter(\.isForeground) + browsers.filter { !$0.isForeground }

        typealias Hit = (score: Int, window: WindowInfo, tab: BrowserTab)
        var tabs: [(window: WindowInfo, tab: BrowserTab)] = []
        var titleHit: Hit?
        for win in wins {
            // Also check the browser's live window title directly so even if an occluded/minimized
            // browser returns 0 tabs from `listBrowserTabs`, an active matching tab STILL matches!
            let score = scoreBrowserTabMatch(win.title, direct)
            if score > (titleHit?.score ?? 0) {
                let tab = BrowserTab(title: win.title, isSelected: true, hwnd: win.hwnd, processName: win.processName)
                titleHit = (score, win, tab)
            }
            for tab in (try? await screen.listTabs(win.hwnd)) ?? [] { tabs.append((win, tab)) }
        }

        func best(_ score: (WindowInfo, BrowserTab) -> Int) -> Hit? {
            var hit: Hit?
            for (win, tab) in tabs {
                let s = score(win, tab)
                if s > (hit?.score ?? 0) { hit = (s, win, tab) }
            }
            return hit
        }
        // Pass 1: Direct match against live tab titles (or the active tab's browser window title,
        // e.g. Dia tab "(39) lofi music" whose window title is "Main: (39) lofi music - YouTube").
        // Pass 2: Memory-recalled tab titles (e.g. "youtube" -> "(39) lofi music" from recent-tabs.json)
        // Pass 3: Fallback to browser window whose live title already matches (e.g. occluded Dia window)
        let found = best { win, tab in
            let score = scoreBrowserTabMatch(tab.title, direct)
            return score == 0 && tab.isSelected ? min(scoreBrowserTabMatch(win.title, direct), 72) : score
        } ?? (remembered.isEmpty ? nil : best { scoreBrowserTabMatch($1.title, remembered) }) ?? titleHit
        guard let (_, win, tab) = found else { return nil }

        try await input.permit?.wait()
        try await offload { [input] in try? input.window(win.hwnd, .focus) }
        if win.isMinimized { try await sleep(80) }
        if !tab.isSelected {
            _ = try? await uia.activateBrowserTab(hwnd: win.hwnd, queries: [tab.title])
            try await sleep(80)
        }
        // Read the POST-switch window title so recent-tabs.json ALWAYS pairs `tab.title` with
        // its own live window title (e.g. "(39) lofi music" <-> "Main: (39) lofi music - YouTube")
        // and NEVER pollutes it with the previous tab's title!
        let fresh = (try? await screen.listWindows())?.first { $0.hwnd == win.hwnd }?.title
        let title = fresh.flatMap { $0 != win.title || tab.isSelected ? $0 : nil } ?? tab.title
        memory.recordVisit(url: urlHint, tabTitle: tab.title, windowTitle: title, processName: win.processName)
        return (win, tab)
    }

    private func tabSearchCandidates(_ query: String, _ urlHint: String?) -> (direct: [String], memory: [String]) {
        var direct: [String] = []
        var remembered: [String] = []
        func push(_ list: inout [String], _ s: String) {
            let t = s.trimmed()
            if t.utf8.count >= 2 && !list.contains(where: { $0.equalsIgnoringASCIICase(t) }) { list.append(t) }
        }
        func addSite(_ key: String) {
            push(&direct, key)
            for alias in siteTabTitleAliases(key) { push(&direct, alias) }
        }
        func recall(_ key: String) {
            for title in memory.lookupRecentTabTitles(key)
            where !direct.contains(where: { $0.equalsIgnoringASCIICase(title) }) { push(&remembered, title) }
        }

        let q = query.trimmed().asciiLowercased()
        addSite(q)
        recall(q)
        if let url = urlHint {
            if let site = siteKeyFromUrl(url) {
                addSite(site)
                recall(site)
            }
            recall(url)
        }
        return (direct, remembered)
    }
}

private func sleep(_ ms: UInt64) async throws { try await Task.sleep(for: .milliseconds(Int64(clamping: ms))) }

func elapsedMs(since start: ContinuousClock.Instant) -> UInt64 {
    UInt64(max(0, (ContinuousClock.now - start) / .milliseconds(1)))
}

// MARK: - Captions

/// Short verbs for the notch and overlay. Never expose clipboard or typed content here.
func actionLabel(_ tool: String) -> String {
    switch tool {
    case "open_app": return "Opening app"
    case "open_url": return "Opening link"
    case "switch_tab": return "Switching tab"
    case "open_path": return "Opening file or folder"
    case "list_apps": return "Finding apps"
    case "list_files": return "Listing files"
    case "read_file": return "Reading file"
    case "list_windows": return "Finding windows"
    case "window_control": return "Managing window"
    case "focus_window": return "Switching windows"
    case "click": return "Clicking"
    case "type_text": return "Typing"
    case "toggle": return "Toggling"
    case "select": return "Selecting"
    case "expand": return "Updating menu"
    case "hotkey", "press", "press_key", "keypress", "key": return "Sending shortcut"
    case "scroll": return "Scrolling"
    case "drag": return "Dragging"
    case "drag_drop": return "Dragging and dropping"
    case "hold_key": return "Holding key"
    case "relative_move": return "Moving pointer"
    case "clipboard_copy_files": return "Copying files"
    case "clipboard_read": return "Reading clipboard"
    case "clipboard_write": return "Copying to clipboard"
    case "draw_strokes": return "Drawing"
    case "snippet": return "Capturing region"
    case "screenshot": return "Capturing screen"
    case "annotate_screen", "highlight": return "Highlighting"
    case "clear_annotations": return "Clearing highlights"
    case "show_numbers": return "Showing numbers"
    case "hide_numbers": return "Hiding numbers"
    case "click_number": return "Clicking number"
    case "inspect": return "Reading controls"
    case "wait", "watch_dom": return "Watching for changes"
    case "memory_save": return "Saving memory"
    case "memory_search": return "Searching memory"
    case "memory_read": return "Reading memory"
    default: return "Working"
    }
}

func actionCaption(_ tool: String, _ args: JSONValue) -> String {
    let arg = { (key: String) in (args[key]?.stringValue ?? "").trimmed() }
    let verb: String, target: String
    switch tool {
    case "open_url": (verb, target) = ("Opening", urlHost(arg("url")))
    case "open_app": (verb, target) = ("Opening", arg("app"))
    case "switch_tab":
        (verb, target) = ("Switching to", (first(args, "target", "query", "title")?.stringValue ?? "").trimmed())
    case "scroll": (verb, target) = ("Scrolling", arg("direction"))
    case "hotkey", "press", "press_key", "keypress", "key": (verb, target) = ("Pressing", arg("keys"))
    case "click", "select", "toggle": (verb, target) = (actionLabel(tool), arg("name"))
    case "clipboard_write", "clipboard_copy_files":
        return args["paste"]?.boolValue == true ? "Pasting" : actionLabel(tool)
    default: return actionLabel(tool)
    }
    return target.isEmpty ? actionLabel(tool) : "\(verb) \(shortLabel(target, 30))"
}

/// The host of `url`, without a user name, password or "www.".
private func urlHost(_ url: String, droppingPort: Bool = false) -> String {
    let rest = url.splitOnce("://").map { String($0.1) } ?? url
    let host = rest.unicodeScalars.prefix { !["/", "?", "#"].contains($0) }
    var out = Substring(host.split(separator: "@", omittingEmptySubsequences: false).last ?? host)
    if droppingPort { out = Substring(out.unicodeScalars.prefix { $0 != ":" }).trimmed()[...] }
    while let cut = String(out).strippingPrefix("www.") { out = cut }
    return String(out)
}

/// The first of `keys` that is present, like `get(a).or_else(|| get(b))`: a present `null` counts.
private func first(_ args: JSONValue, _ keys: String...) -> JSONValue? {
    keys.lazy.compactMap { args[$0] }.first
}

private func has(_ args: JSONValue, _ key: String) -> Bool { args.objectValue?.keys.contains(key) ?? false }

/// `as i32`
private func wrap(_ v: Int) -> Int { Int(Int32(truncatingIfNeeded: v)) }

private func point(_ p: (x: Int, y: Int)) -> PixelPoint { PixelPoint(p.x, p.y) }

private func shortLabel(_ s: String, _ maxChars: Int) -> String {
    let t = s.trimmed()
    return t.scalarCount <= maxChars ? t : t.scalarPrefix(max(maxChars - 1, 0)) + "…"
}

// MARK: - One action

/// The state of one `execute` call.
private final class ToolRun {
    let executor: ToolExecutor
    let tool: String
    let args: JSONValue
    let snap: UiSnapshot?
    let cfg: AppConfig
    let observeAfter: Bool
    let hub: SteeringHub?

    let started = ContinuousClock.now
    /// Subscribed BEFORE dispatch so event-driven DOM waits wake immediately on real events!
    let changes: UiaChangeReceiver?
    /// The observed window, 0 for none.
    let window: Int
    let cursor: CursorAnimator?
    /// Shows nothing of excluded apps.
    let screen: ScreenReader

    var summary = ""
    var output = ""
    var attachedImage: ChatImage?
    var needsRefresh = false
    var settleMs: UInt64 = 24
    var refreshBudget: UInt64 = 0
    var waitUntilChange = false
    var watch: DomWatchSpec?
    var aborted = false

    var uia: UiaEngine { executor.uia }
    var input: GuardedInput { executor.input }
    var isWait: Bool { tool == "wait" || tool == "watch_dom" }
    var isStopped: Bool { hub?.isCancelled ?? false }
    /// For long gestures, which end early when the user presses Stop.
    var stop: () -> Bool {
        { [hub, permit = input.permit] in hub?.isCancelled ?? false || permit?.isRevoked ?? false }
    }

    init(
        _ executor: ToolExecutor, _ tool: String, _ args: JSONValue, _ snap: UiSnapshot?, _ cfg: AppConfig,
        _ observeAfter: Bool, _ hub: SteeringHub?
    ) {
        self.executor = executor
        self.tool = tool
        self.args = args
        self.snap = snap
        self.cfg = cfg
        self.observeAfter = observeAfter
        self.hub = hub
        changes = executor.uiaSignal?.subscribe()
        window = snap?.window.hwnd ?? 0
        cursor = cfg.animateCursor ? executor.cursor : nil
        screen = (executor.reader ?? .live(executor.uia)).withholding(cfg.excludedApps)
    }

    // MARK: Arguments

    func str(_ key: String) -> String? { args[key]?.stringValue }
    func int(_ key: String) -> Int? { args[key]?.intValue }
    func uint(_ key: String) -> UInt64? { args[key]?.uintValue }
    func flag(_ key: String, _ fallback: Bool = false) -> Bool { args[key]?.boolValue ?? fallback }

    /// `x` and `y`, which must fit a screen coordinate.
    func explicitPoint() throws -> PixelPoint? {
        guard let x = int("x"), let y = int("y") else { return nil }
        guard Int32(exactly: x) != nil, Int32(exactly: y) != nil else {
            throw EvaError("out of range integral type conversion attempted")
        }
        return PixelPoint(x, y)
    }

    func node() -> UiNode? { snap?.findNode(id: str("id"), name: str("name")) }

    // MARK: Cursor

    func cue(_ target: PixelPoint?, _ label: String, _ ripple: Bool) throws {
        guard let cursor else { return }
        let at = target ?? actionAnchor(snap)
        if !cursor.glideTo(at.x, at.y, cfg.cursorGlideMs, label, ripple) { throw EvaError("Cancelled by user") }
    }

    /// Like `cue`, but a Stop marks the action as aborted instead of failing it.
    func cueOrAbort(_ target: PixelPoint, _ label: String, _ ripple: Bool, glideMs: UInt64? = nil) {
        if let cursor, !cursor.glideTo(target.x, target.y, glideMs ?? cfg.cursorGlideMs, label, ripple) {
            aborted = true
            output = "Aborted by user override."
        }
    }

    func focusPoint() -> PixelPoint? {
        snap?.nodes.first { $0.hasFocus && !$0.rect.isEmpty }.map { point($0.center) }
    }

    // MARK: Run

    func run() async throws -> ExecutedAction {
        let hasWatch = isWait && parseDomWatchSpec(args, snap) != nil
        // Optional pre-watch delay on `wait(until_change:true, delay_ms:450)` so an immediately
        // preceding click/move animation (e.g. our own chess piece sliding) finishes settling
        // BEFORE capturing the baseline — preventing false wakeups before the opponent replies!
        if observeAfter && isWait && !hasWatch, let delay = uint("delay_ms"), delay > 0 {
            try await sleep(min(delay, 1500))
        }
        try await refuseExcludedApps()
        let baseline = try await visualBaseline(hasWatch: hasWatch)
        try showCue()
        try await refuseConfirmPopup()
        try await permitted()
        try await dispatch()

        var fresh: UiSnapshot?
        if observeAfter {
            if let watch {
                fresh = try await watchDom(watch)
            } else if needsRefresh {
                fresh = try await observe(baseline)
            }
        }
        noteDeadClick(fresh)
        return ExecutedAction(
            tool: tool, summary: summary, output: output, durationMs: elapsedMs(since: started), newSnapshot: fresh,
            attachedImage: attachedImage, abortedByUser: aborted)
    }

    /// Captures a 96x54 luma+edge baseline (~3-5ms) before visual UI actions so the
    /// temporal CV watcher can detect exact transition onset & settle immediately after.
    /// Skipped when watching a semantic parsed-DOM predicate (zero false pixel wakeups!)
    /// or if GPU readback is slow (>85ms, e.g. 4K OpenGL Blender).
    func visualBaseline(hasWatch: Bool) async throws -> LumaFrame? {
        let visual = [
            "click", "select", "toggle", "expand", "hotkey", "scroll", "open_url", "switch_tab", "open_app",
            "open_path", "window_control", "focus_window", "wait",
        ]
        guard observeAfter, !hasWatch, visual.contains(tool) else { return nil }
        // Optional screen-space CV watch crop: explicit `region:[x,y,w,h]` on `wait`, or automatic
        // 8x8 board crop on Chess.com/Lichess so background YouTube PiP videos or ads in the same
        // browser window NEVER trigger false CV wakeups!
        let region = isWait && flag("until_change")
            ? parseExplicitCvRegion(args) ?? snap.flatMap(chessBoardCvRegion) : nil
        let start = ContinuousClock.now
        let hwnd = window != 0 ? window : nil
        let frame = try await offload { [screen] in screen.lumaFrame(hwnd, region) }
        return ContinuousClock.now - start > .milliseconds(85) && tool != "wait" ? nil : frame
    }

    /// Cues for non-spatial tools also run on the zero-model-turn path.
    /// Passive waits skip the glide, so they add 0ms latency and never
    /// stall between the baseline capture and visual-change polling!
    func showCue() throws {
        switch tool {
        case "open_app", "open_url", "switch_tab", "open_path", "list_windows", "list_apps", "list_files", "read_file",
             "memory_search", "memory_read", "memory_save", "inspect", "clear_annotations":
            try cue(nil, actionCaption(tool, args), false)
        case "clipboard_read", "clipboard_write", "clipboard_copy_files":
            try cue(focusPoint(), actionCaption(tool, args), false)
        // Capture before showing a new cue, including full-screen and region snippets.
        case "screenshot", "snippet": cursor?.hide()
        default: break
        }
    }

    /// These tools first try an accessibility action, which `GuardedInput` never sees.
    func refuseConfirmPopup() async throws {
        guard ["click", "type_text", "toggle", "select", "expand", "scroll"].contains(tool) else { return }
        try await offload { [input, window] in try input.shield.check(windows: [window]) }
    }

    /// Call before everything that changes something without `GuardedInput`, which asks by itself.
    func permitted() async throws { try await input.permit?.wait() }

    /// Counts a press that went through accessibility.
    func notePress() { input.permit?.note { $0.clicks += 1 } }

    /// Checks that the keyboard is in the field that the step is meant for. Blocks.
    func checkDestination() throws {
        guard let destination = input.permit?.destination else { return }
        var refusal: String?
        // A field that was just clicked can take a moment to get the keyboard.
        for attempt in 0..<3 {
            if attempt > 0 { usleep(40_000) }
            let live = blocking { [screen] in await screen.focused() }
            refusal = destination.refusal(live: live)
            if refusal == nil {
                if let live, isTextField(live) { input.permit?.note { $0.field = live } }
                return
            }
        }
        throw EvaError(refusal!)
    }

    /// Nothing is read from an excluded app or sent to it.
    func refuseExcludedApps() async throws {
        let apps = cfg.excludedApps
        if apps.isEmpty { return }
        let front = try? await screen.front()
        let shown = args["x"] != nil || args["from_x"] != nil || args["to_x"] != nil
            ? try await offload { [screen] in screen.shownWindows() } : []
        if let refusal = exclusionRefusal(tool, args, seen: snap, front: front, shown, apps) { throw EvaError(refusal) }
    }

    func dispatch() async throws {
        switch tool {
        case "open_url": try await openUrl()
        case "switch_tab": try await switchTab()
        case "open_app": try await openApp()
        case "list_apps": listApps()
        case "open_path": try await openPath()
        case "list_files": try await listFiles()
        case "read_file": try await readFile()
        case "list_windows": try await listWindows()
        case "window_control", "focus_window": try await windowControl()
        case "click": try await click()
        case "type_text": try await typeText()
        case "toggle": try await toggle()
        case "select": try await select()
        case "expand": try await expand()
        case "hotkey", "escape", "press", "press_key", "keypress", "key": try await hotkey()
        case "scroll": try await scroll()
        case "drag": try await drag()
        case "hold_key": try await holdKey()
        case "relative_move": try await relativeMove()
        case "drag_drop": try await dragDrop()
        case "clipboard_copy_files": try await copyFiles()
        case "draw_strokes": try await drawStrokes()
        case "clipboard_read": try await readClipboard()
        case "clipboard_write": try await writeClipboard()
        case "snippet": try await snippet()
        case "annotate_screen", "highlight": try await annotate()
        case "clear_annotations":
            try await clearAnnotations()
            executor.numbers.clear()
            summary = "Cleared screen annotations"
            output = "Cleared all on-screen highlights and drawings."
        case "show_numbers": try await showNumbers()
        case "hide_numbers":
            executor.numbers.clear()
            try await clearAnnotations()
            summary = "Hid control numbers"
            output = "Cleared numbered control badges."
        case "click_number": try await clickNumber()
        case "wait", "watch_dom": try await wait()
        case "inspect":
            // Refresh errors are dropped below, and the model would plan against an empty screen.
            if !AX.trusted() { throw EvaError(AX.accessHelp) }
            summary = "Inspecting UIA DOM"
            output = "Refreshed foreground UIA DOM."
            refresh(settle: 0)
        case "screenshot": try await screenshot()
        case "memory_save": try await saveMemory()
        case "memory_search": try await searchMemory()
        case "memory_read": try await readMemory()
        default: throw EvaError("unknown tool '\(tool)'")
        }
    }

    func refresh(settle ms: UInt64) {
        needsRefresh = true
        settleMs = ms
    }

    // MARK: Apps, tabs and windows

    /// Polls the open windows until `done` accepts them, the time is up or the user presses Stop.
    func pollWindows(every ms: UInt64, limit: UInt64, until done: ([WindowInfo]) async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(Int64(limit))
        while .now < deadline && !isStopped {
            try await sleep(ms)
            if let wins = try? await screen.listWindows(), try await done(wins) { return }
        }
    }

    func focusWindow(_ hwnd: Int) async throws {
        try await offload { [input] in try? input.window(hwnd, .focus) }
    }

    func openUrl() async throws {
        let url = (str("url") ?? "").trimmed()
        if url.isEmpty { throw EvaError("open_url requires non-empty 'url'") }
        let incognito = first(args, "incognito", "private")?.boolValue ?? false
        if !incognito, let site = reusableTabQueryForUrl(url, args),
           let (win, tab) = try await executor.tryActivateExistingTab(site, url, screen) {
            summary = "Switched to \(shortLabel(tab.title, 22))"
            output = "Switched to already-open tab \"\(tab.title)\" in \(win.processName) (avoided duplicate tab for \(url))"
            refresh(settle: 65)
            return
        }
        summary = incognito ? "Opening \(shortLabel(url, 20)) (incognito)" : "Opening \(shortLabel(url, 26))"
        try await permitted()
        output = try await offload { try incognito ? AppCatalog.openUrlIncognito(url) : AppCatalog.openUrl(url) }
        if observeAfter {
            // Wait briefly until the browser opens/switches to the new window or tab
            let before = snap?.window.title ?? ""
            try await pollWindows(every: 160, limit: incognito ? 2200 : 1200) { wins in
                guard let front = wins.first(where: \.isForeground) else { return false }
                return !before.isEmpty && front.title != before
            }
        }
        refresh(settle: 85)
    }

    func switchTab() async throws {
        let target = (first(args, "target", "query", "title", "tab")?.stringValue ?? "").trimmed()
        if target.isEmpty { throw EvaError("switch_tab requires 'target' (or 'query')") }
        let low = target.asciiLowercased()
        if isSelfTargetQuery(low) {
            throw EvaError("Never switch to Eva's own window; target the user's browser tab or app instead")
        }
        func fallback(_ a: String, _ b: String) -> String? {
            first(args, a, b)?.stringValue.map { $0.trimmed() }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let url = fallback("fallback_url", "url")

        // 1. First check ALL open browser windows for an already-open matching tab!
        if let (win, tab) = try await executor.tryActivateExistingTab(target, url, screen) {
            summary = "Switched to \(shortLabel(tab.title, 22))"
            output = "Switched to existing browser tab \"\(tab.title)\" in \(win.processName)"
            return refresh(settle: 65)
        }
        // 2. Check open non-self desktop windows (e.g. Paint, Blender, File Explorer, T3 Code)
        let wins = (try? await screen.listWindows()) ?? []
        if let win = wins.first(where: { !isSelfWindow($0) && mentions($0, low) }) {
            try await offload { [input] in try input.window(win.hwnd, .focus) }
            executor.memory.recordVisit(
                url: nil, tabTitle: win.title, windowTitle: win.title, processName: win.processName)
            summary = "Focused \(shortLabel(win.title, 22))"
            output = "Focused already-open window \"\(win.title)\""
            return refresh(settle: 45)
        }
        // 3. No open tab/window found -> open fallback URL cleanly and wait for
        // the browser to take foreground so subsequent paste/hotkeys never hit the old app!
        if let url {
            summary = "Opening \(shortLabel(target, 22))"
            try await permitted()
            output = "No open '\(target)' tab found; \(try await offload { try AppCatalog.openUrl(url) })"
            if observeAfter {
                let before = snap?.window.title ?? ""
                try await pollWindows(every: 140, limit: 1600) { wins in
                    guard let front = wins.first(where: \.isForeground) else { return false }
                    return isBrowserProcess(front.processName) && (before.isEmpty || front.title != before)
                }
            }
            return refresh(settle: 100)
        }
        // 4. Launch desktop app fallback
        if let app = fallback("fallback_app", "app") {
            summary = "Opening \(shortLabel(app, 22))"
            try await permitted()
            let opened = try await offload { [apps = executor.apps] in try apps.launchApp(app, nil) }
            output = "No open '\(target)' window found; \(opened)"
            return refresh(settle: 85)
        }
        // Return all currently open browser tabs & windows so the LLM can pick immediately!
        var tabs: [String] = []
        for win in wins where isBrowserProcess(win.processName) {
            tabs += ((try? await screen.listTabs(win.hwnd)) ?? []).prefix(12).map {
                "\"\(shortLabel($0.title, 32))\""
            }
        }
        let titles = wins.prefix(8).map { "\"\(shortLabel($0.title, 32))\"" }
        throw EvaError("No open tab or window matching '\(target)'. Open browser tabs: [\(tabs.joined(separator: ", "))]. Open windows: [\(titles.joined(separator: ", "))].")
    }

    func openApp() async throws {
        let app = (str("app") ?? "").trimmed()
        let extra = str("args")
        if app.isEmpty { throw EvaError("open_app requires 'app'") }
        let low = app.asciiLowercased()
        if isSelfTargetQuery(low) {
            throw EvaError("Eva is already running as the overlay agent — never launch or focus Eva's own window; target the user's app or browser instead")
        }
        func match(_ wins: [WindowInfo]) -> WindowInfo? { wins.first { !$0.title.isEmpty && mentions($0, low) } }

        var existing: WindowInfo?
        if extra == nil && isReuseWindowApp(low) { existing = (try? await screen.listWindows()).flatMap(match) }
        if let existing {
            try await focusWindow(existing.hwnd)
            summary = "Focused \(shortLabel(existing.title, 22))"
            output = "Focused already-open '\(existing.title)' (\(existing.processName))"
        } else {
            summary = "Opening \(shortLabel(app, 22))"
            try await permitted()
            output = try await offload { [apps = executor.apps] in try apps.launchApp(app, extra) }
            if observeAfter {
                let slow = isSlowLaunchApp(low)
                try await pollWindows(every: 180, limit: slow ? 4500 : 1500) { wins in
                    guard let launched = match(wins) else { return false }
                    try await focusWindow(launched.hwnd)
                    try await sleep(slow ? 500 : 260)
                    return true
                }
            }
        }
        refresh(settle: 85)
    }

    func listApps() {
        let list = executor.apps.search(str("query"), 24)
        summary = "Listed \(list.count) installed apps"
        output = list.isEmpty
            ? "No matching installed apps found."
            : list.map { "- \($0.name) (\($0.source))" }.joined(separator: "\n")
    }

    func openPath() async throws {
        let path = str("path") ?? ""
        summary = "Opening \(shortLabel(path, 22))"
        try await permitted()
        output = try await offload { try AppCatalog.openPath(path) }
        refresh(settle: 85)
    }

    func listFiles() async throws {
        let path = str("path"), query = str("query")
        let newest = str("sort").map { ["newest", "recent", "modified"].contains($0.asciiLowercased()) }
            ?? path?.trimmed().equalsIgnoringASCIICase("downloads") ?? false
        let (root, entries) = try await offload { try AppCatalog.listFilesSorted(path, query, 30, newest) }
        summary = "Listed \(entries.count) items in \(root)"
        if entries.isEmpty {
            output = "No matching files in \(root)"
            return
        }
        let lines = entries.map {
            $0.isDir ? "[DIR] \($0.name) (\($0.path))" : "[FILE \($0.sizeBytes)B] \($0.name) (\($0.path))"
        }
        output = "Dir: \(root)\(newest ? " (newest first)" : "")\n\(lines.joined(separator: "\n"))"
    }

    func readFile() async throws {
        let path = str("path") ?? "", limit = Int(clamping: uint("max_chars") ?? 1500)
        summary = "Reading \(shortLabel(path, 22))"
        output = try await offload { try AppCatalog.readFilePreview(path, limit) }
    }

    func listWindows() async throws {
        let wins = try await screen.listWindows()
        summary = "Listed \(wins.count) windows"
        output = wins.prefix(20).map {
            "\($0.isForeground ? "*FG* " : $0.isMinimized ? "[min] " : "")\"\($0.title)\" (\($0.processName))"
        }.joined(separator: "\n")
    }

    func windowControl() async throws {
        let actionName = str("action") ?? "focus"
        let low = actionName.asciiLowercased()
        let title = (str("title") ?? "").trimmed().asciiLowercased()
        let hides = low == "minimize" || low == "close"
        if isSelfTargetQuery(title) && !hides {
            throw EvaError("Cannot focus/open Eva's own window — focus the user's browser or target app instead")
        }
        let anyBrowser = ["browser", "my browser", "the browser", "web browser"].contains(title)
        let wins = try await screen.listWindows()
        var target: WindowInfo?
        if title.isEmpty {
            target = wins.first(where: \.isForeground)
            // Allow minimizing/closing if Eva's companion window happens to be foreground
            // and the user explicitly said "minimize this app" with empty title.
            if target == nil && hides && window != 0 { target = snap?.window }
        } else if anyBrowser {
            target = wins.first { isBrowserProcess($0.processName) }
        } else {
            target = wins.first { !isSelfWindow($0) && mentions($0, title) }
        }

        if target == nil && anyBrowser && low == "focus" {
            summary = "Opening default browser"
            try await permitted()
            output = try await offload { try AppCatalog.openUrl("https://www.google.com/") }
            return refresh(settle: 120)
        }
        guard let target else { throw EvaError("no open window matching '\(title)'") }
        let action: WindowAction
        switch low {
        case "minimize": action = .minimize
        case "maximize": action = .maximize
        case "restore": action = .restore
        case "close": action = .close
        default: action = .focus
        }
        let visible = !target.isMinimized && !target.rect.isEmpty
        try cue(visible ? point(target.rect.center) : nil, actionLabel(tool), false)
        try await offload { [input] in try input.window(target.hwnd, action) }
        summary = "\(actionName) \"\(shortLabel(target.title, 20))\""
        output = "Window action '\(actionName)' applied to \"\(target.title)\""
        refresh(settle: 24)
    }

    // MARK: Controls

    func click() async throws {
        let id = str("id"), name = str("name")
        let double = flag("double"), right = flag("right")
        var at = try explicitPoint()
        var node = self.node()
        if node == nil, let n = uint("number"), let (_, badge) = executor.numbers.resolve(Int(clamping: n)) {
            node = snap?.findNode(id: badge.elementId, name: nil)
            at = at ?? badge.center
        }
        let label = node.map { $0.name.isEmpty ? $0.id : $0.name } ?? name ?? id
            ?? at.map { "(\($0.x),\($0.y))" } ?? "target"
        summary = "Clicking \"\(shortLabel(label, 20))\""

        if let coords = node.map({ point($0.center) }) ?? at {
            cueOrAbort(coords, summary, true, glideMs: observeAfter ? cfg.cursorGlideMs : min(cfg.cursorGlideMs, 55))
        }
        if aborted {
            settleMs = 24
            return
        }
        if let node {
            if node.isProtected { throw EvaError("Blocked: '\(node.name)' is a protected password field") }
            // EVA3 §3.1: Re-verify live UIA properties right before clicking so
            // moving/reordering lists or morphed destructive labels abort safely.
            let center = try await liveCenter(node.id, node.role, node.name, node.rect) {
                "stale_target: \($0); refresh controls before clicking"
            } ?? point(node.center)
            // Chromium/Dia web apps (WhatsApp Web, Slack, Discord, Gmail) expose stub default
            // actions on `item`/`group`/`text`/`custom` rows that report success without firing
            // React onClick — use a hardware click!
            let isChromium = snap.map { isChromiumOrBrowser($0.window.processName) } ?? false
            let hardware = double || right
                || (isChromium && !["btn", "link", "tab", "menu", "chk", "rad"].contains(node.role))
            // Prefer instant UIA pattern first, fall back cleanly to a real hardware click.
            if !hardware, let done = try await invoke(node.id, isChromium) {
                output = "\(done) (\"\(node.name)\")"
            } else {
                try ensureForegroundPointerAllowed(
                    cfg.pointerIndependentMode, hardware ? "pointer click" : "click fallback")
                try await sendClick(center, right: right, double: double)
                output = "Sent click to \"\(node.name)\" at (\(center.x),\(center.y))"
            }
        } else if let at {
            try ensureForegroundPointerAllowed(cfg.pointerIndependentMode, "coordinate click")
            try await sendClick(at, right: right, double: double)
            output = "Sent click to (\(at.x),\(at.y))"
        } else {
            let show = { (s: String?) in s.map { "Some(\($0.debugDescription))" } ?? "None" }
            throw EvaError("click target not found (id=\(show(id)), name=\(show(name))); check latest UIA IDs or pass (x,y)")
        }
        refresh(settle: 24)
    }

    func sendClick(_ at: PixelPoint, in hwnd: Int? = nil, right: Bool = false, double: Bool = false) async throws {
        let hwnd = hwnd ?? window
        try await offload { [input] in try input.click(hwnd, at, right: right, double: double) }
    }

    /// The message of an accessibility press that worked.
    ///
    /// CRITICAL: On Chromium/Electron React apps (T3 Code, VS Code, Dia, Chrome, Discord),
    /// a `LegacyIAccessible` default action often reports success without firing React's
    /// pointer `onClick` (e.g. "Show full message") — those always get a verified click.
    func invoke(_ id: String, _ isChromium: Bool) async throws -> String? {
        try Task.checkCancellation()
        try await permitted()
        guard let res = try? await uia.invoke(id), res.usedPattern,
              !(isChromium && res.message.containsText("LegacyIAccessible"))
        else { return nil }
        notePress()
        return res.message
    }

    /// Where the element is now, or `nil` when that cannot be told.
    func liveCenter(
        _ id: String, _ role: String, _ name: String, _ rect: Rect, stale: (String) -> String
    ) async throws -> PixelPoint? {
        let seen = try? await uia.verifyTarget(id, expectedRole: role, expectedName: name, expectedRect: rect)
        switch seen {
        case let .matched(center): return point(center)
        case let .staleTarget(reason): throw EvaError(stale(reason))
        case let .protectedField(name): throw EvaError("Blocked: '\(name)' is a protected password field")
        case .notCached, nil: return nil
        }
    }

    func typeText() async throws {
        let text = str("text") ?? ""
        let clear = flag("clear"), enter = flag("press_enter")
        summary = "Typing \"\(shortLabel(text, 18))\""
        // Labels can change with the first character ("All Clear" to "Clear"), so give the app a few frames.
        settleMs = 60
        var valueSet = false
        if let node = node() {
            if node.isProtected {
                throw EvaError("Blocked: '\(node.name)' is a protected password field; enter credentials manually")
            }
            let center = point(node.center)
            cueOrAbort(center, "Typing", false)
            if aborted { return }
            if let refusal = input.permit?.destination?.refusal(live: nil) { throw EvaError(refusal) }
            if clear && node.role == "edit" && !enter {
                try await permitted()
                valueSet = try await uia.setValue(node.id, text).usedPattern
                if valueSet { input.permit?.note { $0.typed = text } }
            }
            if !valueSet {
                try await offload { [input, window] in try input.tryFocus(window) }
                try await permitted()
                _ = try? await uia.focus(node.id)
                // Also dispatch a click so Chromium/WhatsApp
                // Lexical contenteditable boxes activate their caret cleanly!
                try await offload { [input, window] in try input.tryClick(window, center) }
                try await sleep(25)
            }
        } else if str("id") != nil || str("name") != nil {
            throw EvaError("Typing target missing from the observed window")
        } else {
            try await offload { [input, window] in try input.tryFocus(window) }
            try cue(focusPoint(), "Typing", false)
        }

        let type = !valueSet
        try await offload { [self, input, stop] in
            if type { try checkDestination() }
            if clear && type {
                try input.hotkey(selectAllKeys)
                if text.isEmpty { try input.hotkey("backspace") }
            }
            if type { try input.type(text, stop, resume: checkDestination) }
            if enter {
                if type { try checkDestination() }
                try input.hotkey("enter")
            }
        }
        output = "Typed \(text.scalarCount) chars\(enter ? " + Enter" : "")"
        needsRefresh = true
    }

    func toggle() async throws {
        guard let node = node() else { throw EvaError("toggle target not found") }
        summary = "Toggling \"\(shortLabel(node.name, 20))\""
        cueOrAbort(point(node.center), summary, true)
        if aborted { return }
        try await act(on: node, fallback: "Clicked to toggle \"\(node.name)\"") { try await uia.toggle(node.id) }
    }

    func select() async throws {
        guard let node = node() else { throw EvaError("select target not found") }
        summary = "Selecting \"\(shortLabel(node.name, 20))\""
        try cue(point(node.center), summary, true)
        try await act(on: node, fallback: "Clicked to select \"\(node.name)\"") { try await uia.select(node.id) }
    }

    func expand() async throws {
        let open = flag("expand", true)
        guard let node = node() else { throw EvaError("expand target not found") }
        summary = "\(open ? "Expanding" : "Collapsing") \"\(shortLabel(node.name, 18))\""
        try cue(point(node.center), summary, true)
        try await act(on: node, fallback: "Clicked to toggle expand \"\(node.name)\"") {
            try await uia.expand(node.id, open)
        }
    }

    /// Tries the accessibility action first, then a click on the middle of the control.
    func act(on node: UiNode, fallback: String, _ action: () async throws -> UiaActionResult) async throws {
        try Task.checkCancellation()
        try await permitted()
        if let res = try? await action(), res.usedPattern {
            notePress()
            output = res.message
        } else {
            try await sendClick(point(node.center))
            output = fallback
        }
        refresh(settle: 24)
    }

    func clickNumber() async throws {
        guard let raw = uint("number") else { throw EvaError("click_number requires a positive integer 'number'") }
        let num = Int(clamping: raw)
        func dismiss() async throws {
            executor.numbers.clear()
            try await clearAnnotations()
        }
        guard let (badgeHwnd, badge) = executor.numbers.resolve(num) else {
            try await dismiss()
            throw EvaError("Number #\(num) is not active or has expired. Say 'Show numbers' first.")
        }
        let hwnd = badgeHwnd != 0 ? badgeHwnd : window
        try await offload { [input] in try input.shield.check(windows: [hwnd]) }
        var isStale = false
        let live: PixelPoint?
        do {
            live = try await liveCenter(badge.elementId, badge.role, badge.name, badge.rect) {
                isStale = true
                return "stale_target for #\(num): \($0); say 'Show numbers' to refresh"
            }
        } catch {
            if isStale { try await dismiss() }
            throw error
        }
        let center = live ?? badge.center
        try await dismiss()
        summary = "Clicking #\(num) \"\(shortLabel(badge.name, 18))\""
        try cue(center, summary, true)
        if let done = try await invoke(badge.elementId, snap.map { isChromiumOrBrowser($0.window.processName) } ?? false) {
            output = "\(done) (#\(num) \"\(badge.name)\")"
        } else {
            try ensureForegroundPointerAllowed(cfg.pointerIndependentMode, "click_number")
            try await sendClick(center, in: hwnd)
            output = "Clicked #\(num) \"\(badge.name)\" at (\(center.x),\(center.y))"
        }
        refresh(settle: 24)
    }

    // MARK: Keys and gestures

    func hotkey() async throws {
        let keys = tool == "escape" ? "escape" : extractHotkeyString(args)
        // Hover-routed apps (Blender GHOST 3D viewport, Krita, Excalidraw, Figma, etc.)
        // route shortcuts to whichever panel the pointer is hovering over — automatically
        // hover the active viewport center if no explicit (x,y) was given.
        let hover = try explicitPoint() ?? snap.flatMap(viewportHoverPoint)
        summary = "Pressing \(keys)"
        try cue(hover ?? focusPoint(), summary, false)
        try await sendKeys(keys, hover: hover)
        if let snap, is3dViewportApp(snap) {
            switch keys.trimmed().asciiLowercased() {
            case "ctrl+pageup", "ctrl+pagedown", "alt+p": try await sleep(240)
            case "alt+n", "z", "escape", "esc": try await sleep(120)
            default: break
            }
        }
        output = "Sent hotkey '\(keys)'"
        refresh(settle: 24)
    }

    /// Focuses the observed window, moves the pointer to `hover` if given, and presses `keys`.
    func sendKeys(_ keys: String, hover: PixelPoint?, restMs: UInt32 = 0) async throws {
        try await offload { [self, input, window] in
            try input.tryFocus(window)
            try checkDestination()
            guard let hover else { return try input.hotkey(keys) }
            // Wait here and not while the pointer is away from where the user left it.
            try input.permit?.check()
            try input.raw.batch {
                try input.tryHover(window, hover)
                try input.hotkey(keys)
                usleep(restMs * 1000)
            }
        }
    }

    func scroll() async throws {
        let direction = str("direction") ?? "down"
        let amount = wrap(int("amount") ?? 6)
        let id = str("id"), name = str("name")
        var at: PixelPoint?
        if let x = int("x"), let y = int("y") { at = PixelPoint(wrap(x), wrap(y)) }
        summary = "Scrolling \(direction)"

        func wheel(_ hwnd: Int, _ p: PixelPoint, _ kind: String) async throws {
            try await offload { [input] in try input.scroll(hwnd, p, direction, amount) }
            output = "Sent scroll \(direction) x\(amount) at (\(p.x),\(p.y))\(kind)"
        }
        if let snap {
            let (target, kind) = try resolveScrollTargetPoint(snap, id: id, name: name, explicit: at)
            try cue(target, summary, false)
            // Chromium/Electron scroll patterns frequently report success without moving
            // web scrollers (e.g. LinkedIn/YouTube/Dia). Use a hardware wheel at target
            // directly for browser/Electron hosts, and the scroll pattern for native lists.
            var done: UiaActionResult?
            if let id, at == nil, !isChromiumOrBrowser(snap.window.processName) {
                try Task.checkCancellation()
                try await permitted()
                done = try? await uia.scroll(id, direction: direction)
            }
            if let done, done.usedPattern { output = done.message } else { try await wheel(window, target, " [\(kind)]") }
        } else if id == nil && name == nil {
            guard let front = foregroundWindowRect() else {
                throw EvaError("Scroll requires an active foreground window")
            }
            let center = at ?? PixelPoint((front.left + front.right) / 2, (front.top + front.bottom) / 2)
            try cue(center, summary, false)
            try await wheel(front.hwnd, center, "")
        } else {
            throw EvaError("Scroll by element id/name requires an observed window")
        }
        refresh(settle: 24)
    }

    func drag() async throws {
        try ensureForegroundPointerAllowed(cfg.pointerIndependentMode, "drag")
        let req = try parseDragRequest(args, snap)
        let prefix = req.modifiers.map { "\($0)+" } ?? ""
        let path = "(\(req.from.x),\(req.from.y))->(\(req.to.x),\(req.to.y))"
        summary = req.button != .left || !prefix.isEmpty
            ? "\(prefix)\(req.button.label) drag \(path)" : "Dragging \(path)"
        let opts = DragOptions(
            button: req.button, modifiers: req.modifiers, holdMs: req.holdMs, stepMs: req.stepMs, steps: req.steps,
            durationMs: uint("duration_ms"), easing: str("easing").map(EaseCurve.fromStrLoose) ?? .linear,
            relative: req.relative)
        try cue(req.from, "\(req.button.label) drag", false)
        try await offload { [input, window, cursor, stop] in
            try input.drag(window, req.from, req.to, opts, cursor, stop)
        }
        output = summary
        refresh(settle: req.is3d ? 48 : 24)
    }

    func holdKey() async throws {
        let key = (first(args, "key", "keys")?.stringValue ?? "").trimmed()
        if key.isEmpty { throw EvaError("hold_key requires non-empty 'key'") }
        let ms = min(max(uint("duration_ms") ?? 300, 20), 5000)
        summary = "Holding '\(key)' (\(ms)ms)"
        let held = try await offload { [input, window, stop] in try input.hold(window, key, ms, stop) }
        output = "Held '\(key)' for \(held)ms and released cleanly."
        refresh(settle: 20)
    }

    func relativeMove() async throws {
        try ensureForegroundPointerAllowed(cfg.pointerIndependentMode, "relative_move")
        let dx = wrap(int("dx") ?? 0), dy = wrap(int("dy") ?? 0)
        let ms = min(max(uint("duration_ms") ?? 160, 16), 4000)
        let easing = str("easing").map(EaseCurve.fromStrLoose) ?? .easeInOut
        let delta = "(\(dx < 0 ? "" : "+")\(dx),\(dy < 0 ? "" : "+")\(dy))"
        summary = "Moving pointer \(delta)"
        try await offload { [input, window, stop] in try input.move(window, dx, dy, ms, easing, stop) }
        output = "Moved pointer relatively by \(delta) over \(ms)ms."
        settleMs = 16
    }

    func dragDrop() async throws {
        try ensureForegroundPointerAllowed(cfg.pointerIndependentMode, "drag_drop")
        let source = snap?.findNode(
            id: first(args, "from_id", "id")?.stringValue, name: first(args, "from_name", "name")?.stringValue)
        let from: PixelPoint
        if let source {
            from = point(source.center)
        } else if let x = int("from_x"), let y = int("from_y") {
            from = PixelPoint(wrap(x), wrap(y))
        } else {
            throw EvaError("drag_drop requires from_id/from_name or from_x/from_y")
        }

        var query = str("to_window").map { $0.trimmed().asciiLowercased() }
        if query?.isEmpty == true { query = nil }
        var destination: WindowInfo?
        if let query {
            let wins = try await screen.listWindows()
            let anyBrowser = ["browser", "my browser", "web browser"].contains(query)
            destination = wins.first {
                $0.hwnd != window && (anyBrowser ? isChromiumOrBrowser($0.processName) : mentions($0, query))
            }
            if destination == nil {
                let open = wins.filter { $0.hwnd != window && !$0.title.isEmpty }.prefix(6).map {
                    "\"\(shortLabel($0.title, 28))\""
                }
                throw EvaError("no destination window matching '\(query)' (open windows: \(open.joined(separator: ", ")))")
            }
        }
        let target = snap?.findNode(id: str("to_id"), name: str("to_name"))
        let to: PixelPoint
        if let x = int("to_x"), let y = int("to_y") {
            to = PixelPoint(wrap(x), wrap(y))
        } else if let center = target?.center ?? destination?.rect.center {
            to = point(center)
        } else {
            throw EvaError("drag_drop requires to_window, to_id/to_name, or to_x/to_y")
        }

        let sourceLabel = source.map { shortLabel($0.name, 16) } ?? "(\(from.x),\(from.y))"
        let targetLabel = (query ?? target?.name).map { shortLabel($0, 16) } ?? "(\(to.x),\(to.y))"
        summary = "Dropping \(sourceLabel) -> \(targetLabel)"
        try cue(from, "Dragging to destination", false)
        try await offload { [input, window, cursor, hwnd = destination?.hwnd] in
            try input.dragDrop(window, from, hwnd, to, cursor)
        }
        output = "Dragged \(sourceLabel) from (\(from.x),\(from.y)) and dropped onto \(targetLabel) at (\(to.x),\(to.y))."
        refresh(settle: 60)
    }

    func drawStrokes() async throws {
        try ensureForegroundPointerAllowed(cfg.pointerIndependentMode, "draw_strokes")
        let smooth = flag("smooth", true)
        let strokes = try parseDrawStrokesArgs(args)
        summary = "Drawing \(strokes.count) stroke(s)"
        try cue(strokes.lazy.joined().first { _ in true }, "Drawing", false)
        let browser = snap.map { isChromiumOrBrowser($0.window.processName) } ?? false
        let drawn = try await offload { [input, window, cursor, stop] in
            try input.draw(window, strokes, smooth: smooth, cursor, browser: browser, stop)
        }
        output = "Drew \(drawn) smooth stroke(s) on canvas."
        refresh(settle: 24)
    }

    // MARK: Clipboard

    func copyFiles() async throws {
        let raw = args["paths"]?.arrayValue?.compactMap(\.stringValue) ?? str("path").map { [$0] } ?? []
        let paths = raw.filter { !$0.trimmed().isEmpty }
        let paste = flag("paste")
        let isImage = paths.count == 1
            && [".png", ".jpg", ".jpeg"].contains { paths[0].asciiLowercased().endsWith($0) }
        if flag("as_image") && isImage {
            let (path, w, h) = try await offload { try clipboardWriteImageFile(paths[0]) }
            summary = "\(paste ? "Pasting" : "Copied") image (\(w)x\(h))"
            output = "Copied image pixels (\(w)x\(h)) from \(path) to clipboard\(paste ? " and pasted" : "")."
        } else {
            let files = try await offload { try clipboardWriteFiles(paths) }
            summary = "\(paste ? "Pasting" : "Copied") \(files.count) file(s)"
            output = "Placed \(files.count) file(s) on the clipboard\(paste ? " and pasted" : ""): \(files.joined(separator: ", "))"
        }
        if paste {
            try await sendKeys(pasteKeys, hover: nil)
            refresh(settle: 50)
        }
    }

    func readClipboard() async throws {
        let limit = Int(clamping: uint("max_chars") ?? 4000)
        summary = "Reading clipboard"
        if clipboardIsPrivate(excluded: cfg.excludedApps) {
            throw EvaError("Blocked: the clipboard holds a password or text from an app the user has excluded.")
        }
        switch try await offload({ clipboardRead(limit) }) {
        case let .text(t): output = "Clipboard text (\(t.scalarCount) chars):\n\(t)"
        case let .image(width, height): output = "Clipboard contains an image (\(width)x\(height) px)."
        case .empty: output = "Clipboard is empty."
        }
    }

    func writeClipboard() async throws {
        let text = str("text") ?? "", paste = flag("paste")
        let hover = try explicitPoint()
        let count = text.scalarCount
        summary = "\(paste ? "Pasting" : "Copied") \(count) chars"
        try await offload { try clipboardWriteText(text) }
        if paste {
            try await sendKeys(pasteKeys, hover: hover, restMs: 120)
            refresh(settle: 24)
            output = "Copied \(count) chars to clipboard and pasted."
        } else {
            output = "Copied \(count) chars to the clipboard."
        }
    }

    // MARK: Screen

    func clearAnnotations() async throws { try await offload { clearScreenAnnotations() } }

    /// Blocks. Refuses when the picture would show an excluded app.
    func capture<T>(_ scope: ScreenshotScope, front: Int, _ body: () throws -> T) throws -> T {
        try screen.capture(scope, front: front, cfg.excludedApps, body)
    }

    /// The window in front right now, 0 when that cannot be told.
    func frontWindow() async -> Int { (try? await screen.front())?.hwnd ?? 0 }

    func snippet() async throws {
        let resolution = ScreenResolution.fromStrLoose(str("resolution") ?? "360p")
        let copy = flag("copy_to_clipboard", true)
        let savePath = str("save_path")
        let maxWidth = Int(min(max(uint("max_width") ?? 1920, 240), 1920))
        let crop = (str("crop") ?? "").trimmed().asciiLowercased()
        let query = (str("window") ?? "").trimmed()

        // Optional `window` argument: cleanly focus the target app window or browser tab first!
        var active = snap
        if !query.isEmpty && !isSelfTargetQuery(query) {
            let low = query.asciiLowercased()
            if let win = (try? await screen.listWindows())?.first(where: { !isSelfWindow($0) && mentions($0, low) }) {
                try await focusWindow(win.hwnd)
            } else {
                _ = try await executor.tryActivateExistingTab(query, nil, screen)
            }
            try await sleep(160)
            active = (try? await screen.snapshot(50)) ?? snap
        }
        let region = parseRegionScope(args, active)
        if active?.isExcludedWindow == true { throw EvaError("Blocked: \(excludedWindowNotice)") }
        let front = await frontWindow()
        let res = try await offload { [self] in
            let scope = region
                ?? (["canvas", "content", "viewport"].contains(crop) ? smartContentCropScope(active) : nil) ?? .window
            return try capture(scope, front: front) {
                try captureSnippetSized(resolution, scope, copy, savePath, maxWidth)
            }
        }
        let shot = res.screenshot
        summary = "Snippet \(shot.origWidth)x\(shot.origHeight)\(res.copiedToClipboard ? " (copied)" : "")"
        var extra: [String] = []
        if res.copiedToClipboard { extra.append("Copied crisp PNG image to the clipboard (ready to paste).") }
        if let path = res.savedPath { extra.append("Saved PNG to \(path).") }
        output = "Snippet captured (\(shot.resolution), \(shot.imgWidth)x\(shot.imgHeight), \(shot.sizeBytes) bytes). "
            + "Screen origin=(\(shot.origLeft),\(shot.origTop)), region=\(shot.origWidth)x\(shot.origHeight). "
            + "To click a visual pixel (ix,iy) in this snippet: \(pixelFormula(shot)). \(extra.joined(separator: " "))"
        try finishCapture(shot, attach: flag("attach", true))
    }

    func screenshot() async throws {
        let scopeName = str("scope") ?? "window"
        let copy = flag("copy_to_clipboard")
        let savePath = str("save_path")
        let resolution = ScreenResolution.fromStrLoose(str("resolution") ?? "240p")
        let scope = parseRegionScope(args, snap) ?? (scopeName.equalsIgnoringASCIICase("screen") ? .screen : .window)
        let wantSom = flag("som", cfg.setOfMarkEnabled && !copy && savePath == nil)
        let badges = wantSom ? snap.map(buildSomCandidates) ?? [] : []
        let boxes = flag("annotate") ? snap?.nodes.filter(\.isInteractive).map(\.rect) ?? [] : []

        let front = await frontWindow()
        let (shot, notes, applied) = try await offload { [self] () -> (ScreenshotResult, [String], [SomCandidate]) in
            guard copy || savePath != nil else {
                let (shot, applied) = try capture(scope, front: front) {
                    try captureScreenshotWithSom(resolution, scope, boxes, badges)
                }
                return (shot, [], applied)
            }
            let res = try capture(scope, front: front) { try captureSnippet(resolution, scope, copy, savePath) }
            var notes: [String] = []
            if res.copiedToClipboard { notes.append("Copied image to the clipboard.") }
            if let path = res.savedPath { notes.append("Saved PNG to \(path).") }
            var shot = res.screenshot
            let applied = badges.isEmpty ? [] : (try? applySetOfMark(&shot, badges, resolution.jpegQuality)) ?? []
            return (shot, notes, applied)
        }
        if !applied.isEmpty, let snap { executor.numbers.set(snap.window.hwnd, applied) }
        summary = "Captured \(shot.resolution) \(scopeName) (\((shot.sizeBytes + 512) / 1024)KB)"
        output = "Screenshot captured (\(shot.resolution), \(shot.imgWidth)x\(shot.imgHeight), \(shot.sizeBytes) bytes). "
            + "Screen origin=(\(shot.origLeft),\(shot.origTop)), original size=\(shot.origWidth)x\(shot.origHeight). "
            + "To click a visual pixel (ix,iy) in this image, convert to screen coords: \(pixelFormula(shot))."
            + (notes.isEmpty ? "" : " " + notes.joined(separator: " "))
            + (applied.isEmpty ? "" : " " + formatSomLegend(applied))
        try finishCapture(shot, attach: true)
    }

    func pixelFormula(_ s: ScreenshotResult) -> String {
        "x = \(s.origLeft) + ix*\(s.origWidth)/\(max(s.imgWidth, 1)), y = \(s.origTop) + iy*\(s.origHeight)/\(max(s.imgHeight, 1))"
    }

    func finishCapture(_ shot: ScreenshotResult, attach: Bool) throws {
        let middle = PixelPoint(shot.origLeft + shot.origWidth / 2, shot.origTop + shot.origHeight / 2)
        try cue(middle, actionLabel(tool), false)
        if attach { attachedImage = ChatImage(mimeType: shot.mimeType, base64Data: shot.base64Data) }
    }

    func annotate() async throws {
        let ms = uint("duration_ms") ?? 9000, append = flag("append")
        let items = try parseAnnotationArgs(args, snap)
        let anchor: PixelPoint?
        switch items.first {
        case let .box(x, y, width, height, _, _, _): anchor = PixelPoint(x + width, y + height)
        case let .label(x, y, _, _): anchor = PixelPoint(x, y + 32)
        case let .arrow(_, _, x, y, _, _): anchor = PixelPoint(x, y)
        case let .circle(x, y, _, _, _, _): anchor = PixelPoint(x, y)
        case let .line(points, _, _): anchor = points.first
        case nil: anchor = nil
        }
        try cue(anchor, "", false)
        let count = try await offload { try showScreenAnnotations(items, ms, append) }
        summary = "Highlighted \(count) item(s) on screen"
        output = ms == 0
            ? "Drew \(count) persistent click-through annotation(s) on screen."
            : "Drew \(count) click-through annotation(s) on screen (auto-fades in \((ms &+ 500) / 1000)s)."
    }

    func showNumbers() async throws {
        let snap: UiSnapshot
        if let seen = self.snap { snap = seen } else { snap = try await screen.snapshot(90) }
        if snap.isExcludedWindow { throw EvaError("Blocked: \(excludedWindowNotice)") }
        let badges = buildSomCandidates(snap)
        if badges.isEmpty {
            executor.numbers.clear()
            summary = "No numbered controls found"
            output = "No interactive controls available to number on this window."
            return
        }
        let ttl = UInt64(numberOverlayTTL / .milliseconds(1))
        let count = try await offload { try showScreenAnnotations(candidatesToNumberAnnotations(badges), ttl, false) }
        executor.numbers.set(snap.window.hwnd, badges)
        summary = "Showing \(count) numbered controls"
        output = "Displayed \(count) numbered badges (auto-clears in 20s). \(formatSomLegend(badges))"
    }

    // MARK: Memory

    func saveMemory() async throws {
        let kind = str("kind") ?? "memory", key = str("key") ?? "", content = str("content") ?? ""
        summary = "Saved memory \"\(shortLabel(key, 20))\""
        output = try await offload { [memory = executor.memory] in
            try memory.save(kind: kind, key: key, content: content)
        }
    }

    func searchMemory() async throws {
        let query = str("query") ?? "", limit = Int(clamping: uint("limit") ?? 5)
        let hits = try await offload { [memory = executor.memory] in try memory.search(query, maxHits: limit) }
        summary = "Memory search (\(hits.count) hits)"
        output = hits.isEmpty
            ? "No markdown memory entries matched '\(query)'."
            : hits.map { "[\($0.file)] \($0.heading)\n\($0.snippet)" }.joined(separator: "\n---\n")
    }

    func readMemory() async throws {
        let file = str("file") ?? "scratchpad.md", limit = Int(clamping: uint("max_chars") ?? 2400)
        summary = "Read \(shortLabel(file, 20))"
        output = try await offload { [memory = executor.memory] in try memory.read(file, maxChars: limit) }
    }

    // MARK: Waiting and observing

    func wait() async throws {
        watch = parseDomWatchSpec(args, snap)
        waitUntilChange = flag("until_change")
        let watches = watch != nil
        let fallback: UInt64 = watches ? 12_000 : waitUntilChange ? 15_000 : 500
        let limit: UInt64 = watches || waitUntilChange ? 30_000 : 4_000
        let seconds = uint("seconds").map { $0.multipliedReportingOverflow(by: 1000) }
        let asked = uint("ms") ?? seconds.map { $0.overflow ? .max : $0.partialValue } ?? fallback
        let ms = min(max(asked, 16), limit)
        if let watch {
            summary = "Watching DOM: \(shortLabel(watch.description, 24))"
        } else {
            summary = waitUntilChange ? "Watching for next reply/update" : "Waiting for state settle"
        }
        if !observeAfter && !watches && !waitUntilChange {
            // Mid-batch mechanical settle sleep (e.g. menu open -> submenu hotkey):
            // sleep exact requested duration without burning 350ms on an unused UIA DOM scan!
            let nap = min(ms, 2500)
            aborted = try await pause(nap, orChange: false)
            settleMs = 0
            output = "Slept \(nap)ms for UI settle"
            return
        }
        refresh(settle: min(ms, 60))
        if let watch {
            output = "Watching parsed DOM for \(watch.description) (timeout \(ms)ms)"
        } else if waitUntilChange {
            output = "Monitored screen for new message/change (window \(ms)ms)"
        } else {
            output = "Waited for visual settle (budget \(ms)ms)"
        }
        refreshBudget = ms
    }

    /// Sleeps for up to `ms`, less if the user presses Stop or, with `orChange`, if the screen changes.
    /// Returns whether the user pressed Stop.
    func pause(_ ms: UInt64, orChange: Bool) async throws -> Bool {
        let hub = hub, changes = orChange ? changes : nil
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await sleep(ms) }
            if let hub { group.addTask { await hub.cancelled() } }
            if let changes { group.addTask { _ = try? await changes.changed() } }
            await group.next()
            group.cancelAll()
        }
        try Task.checkCancellation()
        return isStopped
    }

    /// Code-level parsed-DOM element-change trigger: polls the UIA DOM with
    /// zero LLM turns and triggers the EXACT millisecond the target element appears,
    /// disappears, or changes from its baseline value (instantly cancellable via Stop!).
    func watchDom(_ spec: DomWatchSpec) async throws -> UiSnapshot? {
        let deadline = ContinuousClock.now + .milliseconds(Int64(max(refreshBudget, 100)))
        var latest: UiSnapshot?
        var hit: String?
        while true {
            try Task.checkCancellation()
            if isStopped {
                aborted = true
                break
            }
            if let seen = try? await screen.snapshot(90) {
                latest = seen
                hit = evalDomWatchPredicate(spec, seen, snap)
                if hit != nil { break }
            }
            let left = deadline - .now
            if left <= .zero { break }
            if try await pause(UInt64(max(min(left / .milliseconds(1), 60), 1)), orChange: true) {
                aborted = true
                break
            }
        }
        let ms = elapsedMs(since: started)
        if aborted {
            output = "DOM watch cancelled after \(ms)ms."
        } else if let hit {
            output = "[DOM TRIGGERED in \(ms)ms]: \(hit)"
        } else {
            output = "[DOM WATCH TIMEOUT after \(ms)ms]: Condition (\(spec.description)) did not trigger yet."
        }
        return latest
    }

    /// Temporal CV transition watcher: exits the INSTANT the new screen state
    /// paints and stabilizes instead of sleeping fixed multi-second delays!
    func waitForPaint(_ baseline: LumaFrame) async throws -> CvTransitionReport {
        let onset: UInt64, settle: UInt64, poll: UInt64
        switch tool {
        case "open_url", "open_app", "open_path": (onset, settle, poll) = (750, 380, 24)
        case "window_control", "focus_window": (onset, settle, poll) = (180, 140, 20)
        case "wait" where waitUntilChange: (onset, settle, poll) = (refreshBudget, 240, 50)
        case "wait": (onset, settle, poll) = (min(max(refreshBudget, 220), 1000), refreshBudget, 36)
        default: (onset, settle, poll) = (75, 135, 18)
        }
        return try await offload { [stop] stopped in
            waitForVisualTransitionCancellable(baseline, onset, settle, poll) { stop() || stopped.load() }
        }
    }

    func observe(_ baseline: LumaFrame?) async throws -> UiSnapshot? {
        var paint: CvTransitionReport?
        if let baseline {
            paint = try await waitForPaint(baseline)
        } else if settleMs > 0 {
            try await sleep(settleMs)
        }
        try Task.checkCancellation()
        if isStopped { aborted = true }
        if let paint { output += " " + paint.summaryTag }

        // For static-chrome GPU apps (e.g. Blender / games exposing <=8 UIA nodes),
        // if the same window is still foreground after click/hotkey/drag/scroll/wait, reuse
        // the last snapshot in 0ms instead of stalling 400-2180ms re-walking an empty UIA tree!
        if let snap, snap.nodes.count <= 8, window != 0,
           ["click", "hotkey", "drag", "draw_strokes", "scroll", "wait"].contains(tool),
           foregroundWindowRect()?.hwnd == window {
            return try await recheck(snap, paint)
        }
        return try await recheck(try? await screen.snapshot(90), paint)
    }

    /// Browser navigation and sorting can briefly expose the old results.
    /// Rechecks locally only when needed (CV already settled normal clicks & waits!).
    func recheck(_ first: UiSnapshot?, _ paint: CvTransitionReport?) async throws -> UiSnapshot? {
        var fresh = first
        let url = tool == "open_url" ? str("url") ?? "" : ""
        let newDoc = ["docs.new", "sheets.new", "slides.new"].contains { url.containsText($0) }
        let youtubeResults = url.containsText("youtube.com/results?")
        let app = tool == "open_app" ? str("app").map { $0.trimmed().asciiLowercased() } : nil
        let settled = paint.map { $0.changed && $0.settled } ?? false
        let sortsVideos = snap.map { prev in
            isChannel(prev) && node().map { $0.role == "tab" && ["Oldest", "Latest", "Popular"].contains($0.name) } ?? false
        } ?? false

        let budget: UInt64
        switch tool {
        case "open_url" where newDoc: budget = 2800
        case "open_url" where youtubeResults: budget = 2200
        case "open_app": budget = 3200
        case "open_url", "open_path": budget = settled ? 350 : 1100
        case "click" where sortsVideos, "select" where sortsVideos: budget = 700
        case "wait": budget = waitUntilChange || settled ? 0 : min(refreshBudget, 600)
        default: budget = 0
        }

        var triedRestore = false
        while elapsedMs(since: started) < budget, let now = fresh {
            let stillSelf = ["open_url", "open_app", "open_path"].contains(tool) && isSelfProcess(now.window.processName)
            var appReady = true
            if let app {
                let names = ["calc": "calculator", "wt": "terminal", "vscode": "visual studio code",
                             "vs code": "visual studio code"]
                appReady = mentions(now.window, names[app] ?? app)
                // If an already-open minimized app (e.g. Notepad) didn't jump to foreground on launch,
                // automatically restore & focus its window instead of wasting 3 LLM turns!
                if !appReady && !triedRestore && elapsedMs(since: started) >= 450 {
                    let key = app == "calc" ? "calculator" : app
                    if let found = (try? await screen.listWindows())?.first(where: { mentions($0, key) }) {
                        triedRestore = true
                        if found.isMinimized {
                            try await offload { [input] in try? input.window(found.hwnd, .restore) }
                        }
                        try await focusWindow(found.hwnd)
                    }
                }
            }
            let docLoading = newDoc && !now.nodes.contains { n in
                n.role == "doc" && ["document", "spreadsheets", "presentation"].contains {
                    n.value?.containsText("docs.google.com/\($0)/d/") ?? false
                }
            }
            let resultsLoading = (youtubeResults || isYoutubeSearch(now)) && firstVideo(now) == nil
            var pending = stillSelf || docLoading || resultsLoading || !appReady
            if !pending, let prev = snap {
                switch tool {
                case "wait": pending = !hasMeaningfulUiChange(prev, now)
                case "open_url", "open_app", "open_path":
                    pending = !hasMeaningfulUiChange(prev, now) || (isChannel(now) && firstVideo(now) == nil)
                case "click", "select": pending = sortsVideos && firstVideo(prev) == firstVideo(now)
                default: break
                }
            }
            if !pending { break }
            try await sleep(65)
            fresh = try? await screen.snapshot(90)
        }
        return fresh
    }

    func noteDeadClick(_ fresh: UiSnapshot?) {
        guard observeAfter, tool == "click", !has(args, "id"), !has(args, "name"), has(args, "x"), has(args, "y")
        else { return }
        var domChanged = false
        if let fresh, let snap { domChanged = fresh.diff(from: snap) != nil }
        if !domChanged && (output.containsText("CV: unchanged") || !output.containsText("CV: screen changed")) {
            output += " [NO EFFECT — POSSIBLE STALE COORDS]: Clicking (x,y) produced zero visual or DOM change. Controls may have shifted after a filter/dropdown change or been covered by a popup — re-read live UIA IDs or capture a fresh 360p screenshot before clicking again."
        }
    }
}

// MARK: - Names and sites

private let pasteKeys = "cmd+v"
private let selectAllKeys = "cmd+a"

func extractHotkeyString(_ args: JSONValue) -> String {
    let value = first(args, "keys", "key", "combo")
    if let s = value?.stringValue { return s.trimmed() }
    return (value?.arrayValue ?? []).compactMap { $0.stringValue?.trimmed() }.filter { !$0.isEmpty }
        .joined(separator: "+")
}

/// `low` appears in the title or app name of the window. Pass it in lower case.
private func mentions(_ win: WindowInfo, _ low: String) -> Bool {
    win.title.asciiLowercased().containsText(low) || win.processName.asciiLowercased().containsText(low)
}

private func isChannel(_ snap: UiSnapshot) -> Bool {
    snap.nodes.contains { n in
        n.role == "doc" && n.value.map { $0.startsWith("https://www.youtube.com/@") && $0.containsText("/videos") } ?? false
    }
}

private func isYoutubeSearch(_ snap: UiSnapshot) -> Bool {
    snap.nodes.contains { $0.role == "doc" && $0.value?.containsText("youtube.com/results?") ?? false }
}

private func firstVideo(_ snap: UiSnapshot) -> String? {
    snap.nodes.first {
        $0.role == "link" && $0.value?.startsWith("https://www.youtube.com/watch?") ?? false
    }?.name
}

private func isReuseWindowApp(_ low: String) -> Bool {
    [
        "blender", "spotify", "discord", "slack", "obsidian", "notion", "figma", "dia", "chrome", "edge", "msedge",
        "firefox", "brave", "arc", "teams", "steam", "obs",
    ].contains(low)
}

private func isSlowLaunchApp(_ low: String) -> Bool {
    ["blender", "capcut", "gimp", "krita", "photoshop", "obs", "unity", "unreal"].contains { low.containsText($0) }
}

func isSelfTargetQuery(_ q: String) -> Bool {
    let compact = q.asciiLowercased().utf8.filter {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
    }
    return ["eva", "evaexe", "evacomputer"].contains { compact.elementsEqual($0.utf8) }
}

/// Returns a site-matching query when `open_url` targets a root app/site homepage that should
/// switch to an already-open tab instead of spawning a duplicate tab (unless `new_tab: true`).
func reusableTabQueryForUrl(_ url: String, _ args: JSONValue) -> String? {
    if args["new_tab"]?.boolValue == true { return nil }
    let url = url.trimmed(), low = url.asciiLowercased()
    // Never reuse a tab for explicit "create new" domains, search queries, or specific deep pages
    let creates = ["?", "docs.new", "sheets.new", "slides.new", "forms.new", "meet.new", "cal.new", "repo.new"]
    if creates.contains(where: { low.containsText($0) }) { return nil }
    let rest = url.splitOnce("://").map { String($0.1) } ?? url
    let path = rest.splitOnce("/").map { String($0.1.trimmingScalars { $0 == "/" }) } ?? ""
    // Allow root homepages ("", "/", "/feed", "/home") to reuse existing tabs; let deep URLs open directly
    return ["", "home", "feed", "app"].contains(path.asciiLowercased()) ? siteKeyFromUrl(url) : nil
}

private let siteKeys = [
    "web.whatsapp.com": "whatsapp", "whatsapp.com": "whatsapp", "mail.google.com": "gmail",
    "docs.google.com": "google docs", "sheets.google.com": "google sheets", "slides.google.com": "google slides",
    "drive.google.com": "google drive", "calendar.google.com": "google calendar", "gemini.google.com": "gemini",
    "youtube.com": "youtube", "m.youtube.com": "youtube", "x.com": "twitter", "twitter.com": "twitter",
    "github.com": "github", "excalidraw.com": "excalidraw", "linkedin.com": "linkedin", "chess.com": "chess",
    "krillion.io": "krillion", "chatgpt.com": "chatgpt", "claude.ai": "claude", "figma.com": "figma",
    "notion.so": "notion", "reddit.com": "reddit", "netflix.com": "netflix", "twitch.tv": "twitch",
    "instagram.com": "instagram", "perplexity.ai": "perplexity",
]

func siteKeyFromUrl(_ url: String) -> String? {
    let host = urlHost(url.trimmed(), droppingPort: true).asciiLowercased()
    if let key = siteKeys[host] { return key }
    guard let label = host.splitOnce(".")?.0.trimmed() else { return nil }
    return label.utf8.count >= 3 && label != "web" && label != "app" ? label : nil
}

private func siteTabTitleAliases(_ key: String) -> [String] {
    switch key {
    case "whatsapp", "whats app": return ["whatsapp"]
    case "youtube", "you tube", "yt": return ["youtube"]
    case "gmail", "google mail": return ["gmail", "inbox"]
    case "x", "twitter": return ["/ x", "twitter"]
    case "github", "git hub": return ["github"]
    case "excalidraw": return ["excalidraw"]
    case "linkedin", "linked in": return ["linkedin"]
    case "chess", "chess.com": return ["chess"]
    case "krillion", "krillian": return ["krillion"]
    case "chatgpt", "chat gpt": return ["chatgpt"]
    case "claude": return ["claude"]
    case "gemini": return ["gemini"]
    case "google docs", "docs": return ["google docs"]
    case "google drive", "drive": return ["google drive"]
    case "google calendar", "calendar": return ["google calendar"]
    default: return []
    }
}

func isChromiumOrBrowser(_ processName: String) -> Bool {
    let p = processName.asciiLowercased()
    // VS Code's Mac process is only called "Code".
    return p == "code" || isBrowserProcess(processName) || [
        "chrome", "msedge", "dia", "arc", "brave", "firefox", "opera", "vivaldi", "electron", "t3 code", "code.exe",
        "discord", "spotify", "slack", "notion", "obsidian", "figma",
    ].contains { p.containsText($0) }
}

func is3dViewportApp(_ snap: UiSnapshot) -> Bool {
    [
        "blender", "maya", "houdini", "cinema", "unity", "unreal", "godot", "fusion", "solidworks", "freecad",
        "zbrush", "nomad", "3dsmax",
    ].contains { mentions(snap.window, $0) }
}

// MARK: - Geometry arguments

struct ParsedDragRequest: Equatable, Sendable {
    var from: PixelPoint
    var to: PixelPoint
    var button: MouseButton
    var modifiers: String?
    var holdMs: UInt64?
    var stepMs: UInt64?
    var steps: Int?
    var relative: Bool
    var is3d: Bool
}

func parseDragRequest(_ args: JSONValue, _ snap: UiSnapshot?) throws -> ParsedDragRequest {
    let is3d = snap.map(is3dViewportApp) ?? false
    var start: PixelPoint?
    if let x = first(args, "from_x", "start_x", "x")?.intValue, let y = first(args, "from_y", "start_y", "y")?.intValue {
        start = PixelPoint(wrap(x), wrap(y))
    }
    let from: PixelPoint
    if let known = start ?? snap.flatMap(viewportHoverPoint) ?? snap.map({ point($0.window.rect.center) }) {
        from = known
    } else if let front = foregroundWindowRect() {
        from = PixelPoint((front.left + front.right) / 2, (front.top + front.bottom) / 2)
    } else {
        throw EvaError("drag requires from_x/from_y or an active window")
    }

    let hasDelta = has(args, "dx") || has(args, "dy")
    let to: PixelPoint
    if let x = first(args, "to_x", "end_x")?.intValue, let y = first(args, "to_y", "end_y")?.intValue {
        to = PixelPoint(wrap(x), wrap(y))
    } else if hasDelta {
        to = PixelPoint(from.x + wrap(args["dx"]?.intValue ?? 0), from.y + wrap(args["dy"]?.intValue ?? 0))
    } else {
        throw EvaError("drag requires to_x/to_y or dx/dy")
    }

    let button = first(args, "button", "mouse_button")?.stringValue.map(MouseButton.fromStrLoose)
        ?? (is3d && start == nil && hasDelta ? .middle : .left)
    var modifiers = first(args, "modifiers", "modifier")?.stringValue?.trimmed()
    if modifiers?.isEmpty == true { modifiers = nil }
    let steps = args["steps"]?.intValue.map(wrap)
    var stepMs: UInt64? = is3d ? 8 : nil
    if let duration = args["duration_ms"]?.uintValue {
        stepMs = min(max(duration / UInt64(max(steps ?? 28, 4)), 2), 50)
    }
    return ParsedDragRequest(
        from: from, to: to, button: button, modifiers: modifiers,
        holdMs: args["hold_ms"]?.uintValue ?? (is3d ? 36 : nil), stepMs: stepMs, steps: steps,
        relative: args["relative"]?.boolValue ?? (button == .middle || (is3d && modifiers != nil)), is3d: is3d)
}

/// For hover-routed creative / 3D apps (Blender GHOST 3D viewport, Krita, Figma, Excalidraw),
/// return the main viewport center so keyboard shortcuts route reliably into the canvas
/// even when the user's physical cursor is on another monitor or near the Dynamic Notch.
func viewportHoverPoint(_ snap: UiSnapshot) -> PixelPoint? {
    let r = snap.window.rect
    if r.width < 120 || r.height < 120 { return nil }
    if mentions(snap.window, "blender") {
        // Blender's 3D Viewport sits slightly left-of-center because Outliner + Properties sit on the right.
        return PixelPoint(r.left + r.width * 42 / 100, r.top + r.height * 46 / 100)
    }
    let canvases = [
        "excalidraw", "figma", "tldraw", "miro", "canva", "whiteboard", "krita", "photoshop", "photopea", "gimp",
        "illustrator", "maya", "houdini", "cinema", "unity", "unreal", "godot", "mspaint", "paint", "draw.io",
        "diagrams.net",
    ]
    return canvases.contains { mentions(snap.window, $0) } ? point(r.center) : nil
}

private func parsePoints(_ value: JSONValue?) -> [PixelPoint] {
    (value?.arrayValue ?? []).compactMap { pt in
        let pair = pt.arrayValue ?? []
        let (x, y) = pair.count >= 2 ? (pair[0], pair[1]) : (pt["x"] ?? .null, pt["y"] ?? .null)
        guard let x = x.intValue, let y = y.intValue else { return nil }
        return PixelPoint(wrap(x), wrap(y))
    }
}

/// `[[[x, y], ...], ...]`
func strokesJSON(_ strokes: [[PixelPoint]]) -> JSONValue {
    .array(strokes.map { .array($0.map { .array([.int(Int64($0.x)), .int(Int64($0.y))]) }) })
}

/// Recenter out-of-bounds geometry on new blank paper only. Use one transform
/// for every stroke so wheel centers and shared edges stay aligned.
func fitPaper(_ args: inout JSONValue, _ paper: Rect) {
    guard let lines = try? parseDrawStrokesArgs(args) else { return }
    let points = lines.joined()
    guard let x0 = points.map(\.x).min(), let x1 = points.map(\.x).max(), let y0 = points.map(\.y).min(),
          let y1 = points.map(\.y).max()
    else { return }
    if x0 >= paper.left && y0 >= paper.top && x1 <= paper.right && y1 <= paper.bottom { return }
    let w = Double(max(x1 - x0, 1)), h = Double(max(y1 - y0, 1))
    let k = min(0.88 * min(Double(paper.right - paper.left) / w, Double(paper.bottom - paper.top) / h), 1)
    func move(_ v: Int, _ low: Int, _ high: Int, _ from: Int, _ to: Int) -> Int {
        let moved = ((Double(from + to) + k * Double(2 * v - low - high)) * 0.5).rounded()
        return Int(Int32(min(max(moved, Double(Int32.min)), Double(Int32.max))))
    }
    let moved = lines.map { line in
        line.map { PixelPoint(move($0.x, x0, x1, paper.left, paper.right), move($0.y, y0, y1, paper.top, paper.bottom)) }
    }
    // The points already include tessellated circles and arcs.
    args = ["strokes": strokesJSON(moved), "smooth": .bool(args["smooth"]?.boolValue ?? true)]
}

func parseDrawStrokesArgs(_ args: JSONValue) throws -> [[PixelPoint]] {
    var strokes = (args["strokes"]?.arrayValue ?? []).map { parsePoints($0["points"] ?? $0) }
    strokes.append(parsePoints(args["points"]))
    strokes.removeAll { $0.count < 2 }

    for shape in args["shapes"]?.arrayValue ?? [] {
        func int(_ keys: String..., or fallback: Int) -> Int {
            keys.lazy.compactMap { shape[$0] }.first?.intValue.map(wrap) ?? fallback
        }
        func count(_ keys: String..., or fallback: Int) -> Int {
            keys.lazy.compactMap { shape[$0] }.first?.uintValue.map { Int(clamping: $0) } ?? fallback
        }
        let cx = int("cx", "x", or: 0), cy = int("cy", "y", or: 0)
        let kind = (shape["type"]?.stringValue ?? "").asciiLowercased()
        switch kind {
        case "circle", "oval", "ellipse", "arc":
            let rx = int("rx", "r", "radius", or: 40)
            let ry = int("ry", or: rx)
            let (w, h) = (max(abs(rx), 4), max(abs(ry), 4))
            if kind == "arc" {
                strokes.append(generateArcPoints(
                    cx, cy, w, h, shape["start_deg"]?.doubleValue ?? 180, shape["end_deg"]?.doubleValue ?? 360,
                    count("segments", or: 20)))
            } else {
                strokes.append(generateEllipsePoints(cx, cy, w, h, count("segments", or: 32)))
            }
        case "rect", "rectangle", "box":
            let x = int("x", or: 0), y = int("y", or: 0)
            let w = int("width", "w", or: 100), h = int("height", "h", or: 80)
            strokes.append([
                PixelPoint(x, y), PixelPoint(x + w, y), PixelPoint(x + w, y + h), PixelPoint(x, y + h), PixelPoint(x, y),
            ])
        case "polygon", "poly", "line", "curve", "polyline":
            var points = parsePoints(shape["points"])
            if points.count < 2 { break }
            if kind == "polygon" || kind == "poly", points.first != points.last { points.append(points[0]) }
            strokes.append(points)
        case "star":
            let outer = int("r_outer", "r", or: 50)
            strokes.append(generateStarPoints(
                cx, cy, max(abs(outer), 6), max(abs(int("r_inner", or: outer / 2)), 3), count("tips", "points", or: 5)))
        default: break
        }
    }
    if strokes.isEmpty {
        throw EvaError(#"draw_strokes requires 'strokes' ([[[x,y],...]]) or 'shapes' ([{"type":"circle|arc|rect|polygon|star",...}])"#)
    }
    return strokes
}

// Non-spatial actions appear near the upper-left of the active window, away from the notch.
private func actionAnchor(_ snap: UiSnapshot?) -> PixelPoint {
    let bounds: Rect
    if let win = snap?.window, !win.isMinimized, !win.rect.isEmpty {
        bounds = win.rect
    } else if let front = foregroundWindowRect() {
        bounds = Rect(left: front.left, top: front.top, right: front.right, bottom: front.bottom)
    } else {
        return PixelPoint(96, 144)
    }
    return PixelPoint(bounds.left + min(bounds.width / 4, 96), bounds.top + min(bounds.height / 3, 154))
}

/// Computes a clean, chrome-free content/canvas crop region for Paint, Blender 3D Viewport,
/// or browser web canvases (Excalidraw/Figma/whiteboards) without hardcoding screen sizes.
/// Blocks: it may take a screenshot.
private func smartContentCropScope(_ snap: UiSnapshot?) -> ScreenshotScope? {
    guard let snap else { return nil }
    let r = snap.window.rect
    if r.width < 120 || r.height < 120 { return nil }
    let process = snap.window.processName.asciiLowercased()
    func part(_ left: Int, _ top: Int, _ width: Int, _ height: Int) -> ScreenshotScope {
        .region(
            left: r.left + r.width * left / 100, top: r.top + r.height * top / 100, width: r.width * width / 100,
            height: r.height * height / 100)
    }
    // MS Paint: crop tightly to the painted (or blank) canvas (strips dark backdrop, ribbon & status bar!)
    if process.containsText("mspaint") {
        if let c = (try? captureScreenshot(.p360, .window))?.paintedCanvas() {
            return .region(left: c.left, top: c.top, width: max(c.right - c.left, 80), height: max(c.bottom - c.top, 80))
        }
        return part(19, 25, 62, 68)
    }
    // Blender: crop cleanly to the 3D Viewport (excludes Outliner, Properties & Timeline!)
    if process.containsText("blender") { return part(4, 11, 74, 75) }
    // Browser web canvas (Excalidraw, Figma, etc.): crop to `doc` element, trimming top toolbar
    guard let doc = snap.nodes.first(where: { $0.role == "doc" && $0.rect.width > 200 })?.rect else { return nil }
    let trims = snap.window.title.asciiLowercased().containsText("excalidraw")
    let top = trims ? doc.height * 11 / 100 : 0, bottom = trims ? doc.height * 8 / 100 : 0
    return .region(
        left: doc.left, top: doc.top + top, width: max(doc.width, 80), height: max(doc.height - top - bottom, 80))
}

/// `region: [x, y, width, height]`. `.some(nil)` when it has four values that are not all whole numbers.
private func regionArg(_ args: JSONValue) -> ScreenArea?? {
    guard let list = args["region"]?.arrayValue, list.count >= 4 else { return .none }
    let v = list.prefix(4).compactMap { $0.intValue.map(wrap) }
    return .some(v.count == 4 ? ScreenArea(left: v[0], top: v[1], width: v[2], height: v[3]) : nil)
}

func parseRegionScope(_ args: JSONValue, _ snap: UiSnapshot?) -> ScreenshotScope? {
    if let given = regionArg(args) {
        guard let a = given else { return nil }
        if a.width > 4 && a.height > 4 { return .region(left: a.left, top: a.top, width: a.width, height: a.height) }
    }
    if let x = args["x"]?.intValue, let y = args["y"]?.intValue, let w = first(args, "width", "w")?.intValue,
       let h = first(args, "height", "h")?.intValue, w > 4, h > 4 {
        return .region(left: wrap(x), top: wrap(y), width: wrap(w), height: wrap(h))
    }
    let id = args["id"]?.stringValue, name = args["name"]?.stringValue
    guard id != nil || name != nil, let rect = snap?.findNode(id: id, name: name)?.rect else { return nil }
    let pad = 16
    return .region(
        left: rect.left - pad, top: rect.top - pad, width: max(rect.width + pad * 2, 24),
        height: max(rect.height + pad * 2, 24))
}

private func parseAnnotation(_ obj: JSONValue, _ snap: UiSnapshot?) -> [AnnotationItem] {
    let color = obj["color"]?.stringValue
    let label = first(obj, "label", "text")?.stringValue
    let kind = (obj["type"]?.stringValue ?? "box").asciiLowercased()
    func int(_ keys: String...) -> Int? { keys.lazy.compactMap { obj[$0] }.first?.intValue.map(wrap) }

    // Auto-resolve UIA element id / name into exact screen bounding box + optional pointer arrow!
    let id = obj["id"]?.stringValue, name = obj["name"]?.stringValue
    if id != nil || name != nil, let node = snap?.findNode(id: id, name: name) {
        let pad = 6
        let x = node.rect.left - pad, y = node.rect.top - pad
        let w = max(node.rect.width + pad * 2, 24), h = max(node.rect.height + pad * 2, 20)
        let text = label ?? (node.name.isEmpty ? nil : node.name)
        var out: [AnnotationItem] = kind == "circle" || kind == "oval"
            ? [.circle(cx: x + w / 2, cy: y + h / 2, rx: max(w / 2, 16), ry: max(h / 2, 14), color: color, label: text)]
            : [.box(x: x, y: y, width: w, height: h, color: color, label: text)]
        if obj["arrow"]?.boolValue ?? false {
            out.append(.arrow(fromX: x - 68, fromY: y - 34, toX: x - 4, toY: y + h / 2, color: color))
        }
        return out
    }

    switch kind {
    case "arrow":
        guard let x1 = int("from_x", "x1"), let y1 = int("from_y", "y1"), let x2 = int("to_x", "x2"),
              let y2 = int("to_y", "y2")
        else { return [] }
        return [.arrow(fromX: x1, fromY: y1, toX: x2, toY: y2, color: color, label: label)]
    case "circle", "oval", "ellipse":
        guard let cx = int("cx", "x"), let cy = int("cy", "y"), let rx = int("rx", "r", "radius") else { return [] }
        return [.circle(cx: cx, cy: cy, rx: rx, ry: int("ry"), color: color, label: label)]
    case "line", "polyline", "stroke", "freehand":
        let points = parsePoints(obj["points"])
        return points.count < 2 ? [] : [.line(points: points, color: color, width: obj["width"]?.doubleValue.map(Float.init))]
    case "label", "text", "callout":
        guard let x = int("x"), let y = int("y"), let label else { return [] }
        return [.label(x: x, y: y, text: label, color: color)]
    default:
        guard let x = int("x"), let y = int("y"), let w = int("width", "w"), let h = int("height", "h") else { return [] }
        let alpha = obj["fill_alpha"]?.uintValue.map { UInt8(truncatingIfNeeded: $0) }
        return [.box(x: x, y: y, width: w, height: h, color: color, label: label, fillAlpha: alpha)]
    }
}

func parseAnnotationArgs(_ args: JSONValue, _ snap: UiSnapshot?) throws -> [AnnotationItem] {
    let out = (args["items"]?.arrayValue ?? [args]).flatMap { parseAnnotation($0, snap) }
    if out.isEmpty {
        throw EvaError("annotate_screen requires 'id'/'name' (UIA target), explicit box/circle/arrow/line/label args, or 'items' array")
    }
    return out
}

private func parseExplicitCvRegion(_ args: JSONValue) -> ScreenArea? {
    regionArg(args)?.flatMap { $0.width >= 24 && $0.height >= 24 ? $0 : nil }
}

private func chessBoardCvRegion(_ snap: UiSnapshot) -> ScreenArea? {
    let title = snap.window.title.asciiLowercased()
    let url = (snap.nodes.first { $0.role == "doc" }?.value ?? "").asciiLowercased()
    guard title.containsText("chess.com") || title.containsText("lichess") || url.containsText("chess.com")
        || url.containsText("lichess.org")
    else { return nil }
    return snap.nodes.first {
        $0.role == "img" && $0.rect.width >= 260 && $0.rect.height >= 260 && abs($0.rect.width - $0.rect.height) <= 24
    }.map { ScreenArea(left: $0.rect.left, top: $0.rect.top, width: $0.rect.width, height: $0.rect.height) }
}

// MARK: - DOM watch

struct DomWatchSpec: Sendable, CustomStringConvertible {
    var waitForButton: String?
    var waitFor: String?
    var waitGone: String?
    var watchId: String?
    var watchName: String?
    var watchText: String?
    var currentValue: String?

    var description: String {
        if let s = waitForButton { return "enabled button '\(s)'" }
        if let s = waitFor { return "appear '\(s)'" }
        if let s = waitGone { return "disappear '\(s)'" }
        if let s = watchText { return "change/new reply after '\(s)'" }
        let target = watchName ?? watchId ?? "element"
        return currentValue.map { "'\(target)' change from '\($0)'" } ?? "'\(target)' change"
    }
}

private func textMatchesNeedle(_ haystack: String, _ needle: String) -> Bool {
    let n = Array(needle.trimmed().asciiLowercased().utf8), h = Array(haystack.asciiLowercased().utf8)
    if n.isEmpty || h.count < n.count { return false }
    func isWord(_ b: UInt8) -> Bool { b < 128 && Unicode.Scalar(b).isAlphanumeric }
    // For short single alphanumeric words (e.g. "RARE", "PLAY", "DONE"), require word boundaries
    // so "RARE" matches "RARE · 60" but NEVER falsely matches "rarer"!
    guard n.count <= 7 && n.allSatisfy(isWord) else { return haystack.asciiLowercased().containsText(needle.trimmed().asciiLowercased()) }
    return (0...(h.count - n.count)).contains { i in
        h[i..<(i + n.count)].elementsEqual(n) && (i == 0 || !isWord(h[i - 1]))
            && (i + n.count == h.count || !isWord(h[i + n.count]))
    }
}

/// The non-empty parts of `a|b|c`.
private func alternatives(_ pattern: String) -> [String] {
    pattern.unicodeScalars.split(separator: "|").map { String($0).trimmed() }.filter { !$0.isEmpty }
}

/// The part of `pattern` found in the node.
private func matchingPart(_ node: UiNode, _ pattern: String, ignoreValue: Bool = false) -> String? {
    alternatives(pattern).first { part in
        textMatchesNeedle(node.name, part)
            || (!ignoreValue && node.value.map { textMatchesNeedle($0, part) } ?? false)
            || textMatchesNeedle(node.automationId, part)
    }
}

private func stateSignature(_ node: UiNode) -> String {
    [node.name, node.value ?? "", node.state ?? ""].map { $0.trimmed() }.joined(separator: "|")
}

func hasSemanticDomWatch(_ args: JSONValue) -> Bool { parseDomWatchSpec(args, nil) != nil }

func parseDomWatchSpec(_ args: JSONValue, _ snap: UiSnapshot?) -> DomWatchSpec? {
    func text(_ keys: String...) -> String? {
        keys.lazy.compactMap { args[$0]?.stringValue?.trimmed() }.first { !$0.isEmpty }
    }
    func textOrList(_ keys: String...) -> String? {
        keys.lazy.compactMap { key -> String? in
            args[key]?.stringValue?.trimmed()
                ?? args[key]?.arrayValue?.compactMap { $0.stringValue?.trimmed() }.filter { !$0.isEmpty }
                .joined(separator: "|")
        }.first { !$0.isEmpty }
    }
    var spec = DomWatchSpec(
        waitForButton: textOrList("wait_for_button"),
        waitFor: textOrList("wait_for", "until_appears", "appear"),
        waitGone: textOrList("wait_gone", "until_gone", "disappear"),
        watchId: text("watch_id", "id"),
        watchName: text("watch_name", "name"),
        watchText: text("watch_text", "last_message"),
        currentValue: text("current_value", "current", "from_value"))
    let targets = [spec.waitForButton, spec.waitFor, spec.waitGone, spec.watchId, spec.watchName, spec.watchText]
    if targets.allSatisfy({ $0 == nil }) { return nil }
    // If caller passed watch_id/watch_name without explicit current_value, snapshot its current
    // text/value/state from the last snapshot automatically!
    if spec.currentValue == nil && (spec.watchId != nil || spec.watchName != nil) {
        spec.currentValue = snap?.findNode(id: spec.watchId, name: spec.watchName).map(stateSignature)
    }
    return spec
}

/// Match only a unique enabled action, even if the same words appear in surrounding text.
func enabledButton(_ snap: UiSnapshot, _ names: String) -> UiNode? {
    let names = alternatives(names)
    let found = snap.nodes.lazy.filter { node in
        node.role == "btn" && node.isEnabled && names.contains { $0.equalsIgnoringASCIICase(node.name.trimmed()) }
    }.prefix(2)
    return found.count == 1 ? found.first : nil
}

/// Evaluates a semantic parsed-DOM watch condition against a live `UiSnapshot`.
/// Returns the reason the exact instant the condition triggers, or `nil` to keep polling.
func evalDomWatchPredicate(_ spec: DomWatchSpec, _ snap: UiSnapshot, _ baseline: UiSnapshot?) -> String? {
    let title = snap.window.title
    if let names = spec.waitForButton {
        return enabledButton(snap, names).map { "Enabled \($0.name) (\($0.id))" }
    }
    if let needle = spec.waitFor {
        if let part = alternatives(needle).first(where: { textMatchesNeedle(title, $0) }) {
            return "Window title now matches '\(part)': \"\(title)\""
        }
        // Skip the typed value of a focused `edit` input so
        // `type_text("Siam") -> wait(wait_for="Siam")` waits for real search results rather than
        // immediately matching the search input box itself! Still matches its name (e.g. "Your answer").
        for node in snap.nodes {
            if let part = matchingPart(node, needle, ignoreValue: node.role == "edit" && node.hasFocus) {
                return "Element matching '\(part)' appeared: \(node.id) \(node.role) \"\(node.name)\""
            }
        }
        return nil
    }
    if let needle = spec.waitGone {
        let present = alternatives(needle).contains { textMatchesNeedle(title, $0) }
            || snap.nodes.contains { matchingPart($0, needle) != nil }
        return present ? nil : "Element matching '\(needle)' disappeared from DOM."
    }
    if let anchor = spec.watchText {
        let low = anchor.asciiLowercased()
        func tail(_ s: UiSnapshot) -> [String]? {
            guard let at = s.nodes.lastIndex(where: { matchingPart($0, low) != nil }) else { return nil }
            return s.nodes[(at + 1)...].filter { !$0.name.trimmed().isEmpty }.map { "\($0.role):\($0.name.trimmed())" }
        }
        guard let before = baseline.flatMap(tail) else {
            return baseline.flatMap { snap.diff(from: $0) }.map { "DOM changed while watching '\(anchor)': \($0)" }
        }
        guard let now = tail(snap) else { return "Watched text '\(anchor)' scrolled/changed in DOM." }
        return now == before ? nil : "New content appeared after '\(anchor)' (latest: \(now.last ?? ""))."
    }

    // Element value/text/state change watch (`watch_id` / `watch_name` + `current_value`)
    guard let old = spec.currentValue else { return nil }
    guard let node = snap.findNode(id: spec.watchId, name: spec.watchName) else {
        return "Watched element (was '\(old)') is no longer present / replaced in DOM."
    }
    let signature = stateSignature(node), was = old.trimmed()
    let unchanged = signature.equalsIgnoringASCIICase(was)
        || [node.name, node.value, node.state].contains { $0?.trimmed().equalsIgnoringASCIICase(was) ?? false }
    return unchanged ? nil : "Watched element \(node.id) (\(node.role)) changed from '\(old)' -> '\(signature)'"
}

// MARK: - Scroll target

/// Picks the best screen `(x, y)` coordinate to receive a hardware scroll wheel event.
/// When no explicit `id`/`name`/`(x, y)` is passed (including instant `"scroll down"` voice
/// commands), automatically detects open popups/overlays/dropdowns (e.g. YouTube's right-anchored
/// Accounts menu, year picker dropdowns, or scrollable modal lists) so the wheel scrolls the
/// active popup instead of hitting the locked background page at the window center.
func resolveScrollTargetPoint(
    _ snap: UiSnapshot, id: String?, name: String?, explicit: PixelPoint?
) throws -> (point: PixelPoint, kind: String) {
    if let explicit { return (explicit, "coords") }
    if id != nil || name != nil {
        guard let node = snap.findNode(id: id, name: name) else { throw EvaError("Scroll target missing") }
        return (point(node.center), "element")
    }
    let win = snap.window.rect
    let winW = max(win.width, 1), winH = max(win.height, 1)
    func middle(_ r: Rect) -> PixelPoint { PixelPoint((r.left + r.right) / 2, (r.top + r.bottom) / 2) }
    func union(_ a: Rect, _ b: Rect) -> Rect {
        Rect(left: min(a.left, b.left), top: min(a.top, b.top), right: max(a.right, b.right), bottom: max(a.bottom, b.bottom))
    }

    // 1. Explicit floating overlay/popup menu or dialog (e.g. dropdown list, Accounts popover)
    let overlays = snap.nodes.filter {
        ($0.layer == .menu || $0.layer == .dialog || $0.layer == .sheet) && !$0.rect.isEmpty
            && $0.rect.width < winW * 85 / 100
    }
    var container: (node: UiNode, scrolls: Int, area: Int)?
    for node in overlays where node.rect.height >= 80 && node.rect.width >= 90 {
        let scrolls = node.actions.contains(.scroll) ? 1 : 0, area = node.rect.width * node.rect.height
        // The last of equals wins, like `max_by_key`.
        if let best = container, (scrolls, area) < (best.scrolls, best.area) { continue }
        container = (node, scrolls, area)
    }
    if let container { return (point(container.node.center), "overlay") }
    if overlays.count >= 3 {
        let all = overlays.dropFirst().reduce(overlays[0].rect) { union($0, $1.rect) }
        if all.bottom - all.top >= 80 && all.right - all.left < winW * 75 / 100 { return (middle(all), "overlay_menu") }
    }

    // 2. Narrow scrollable sub-container (dropdown list, Accounts scroller, modal pane)
    let focus = snap.nodes.first { $0.hasFocus && !$0.rect.isEmpty }?.center
    var panel: (node: UiNode, score: Int)?
    for node in snap.nodes {
        let r = node.rect
        guard node.actions.contains(.scroll), !r.isEmpty, r.width >= 100, r.height >= 100, r.width < winW * 78 / 100
        else { continue }
        let score = (focus.map { r.containsPoint($0.x, $0.y) } ?? false ? 1000 : 0)
            + (["list", "menu", "combo"].contains(node.role) ? 200 : 0) + r.height * 100 / winH
        if panel.map({ score > $0.score }) ?? true { panel = (node, score) }
    }
    if let panel { return (point(panel.node.center), "scrollable_panel") }

    // 3. Narrow floating vertical popup column (e.g. YouTube's right-anchored "Accounts" channel
    //    switcher where Chromium exposes stacked `menu`/`item`/`link`/`btn` rows inside a ~320px
    //    overlay without advertising a menu layer or a scroll action).
    let chromeBottom = win.top + 92
    let rows = snap.nodes.filter {
        ["menu", "item", "link", "btn"].contains($0.role) && !$0.rect.isEmpty && $0.rect.top >= chromeBottom
            && (90...460).contains($0.rect.width) && (20...110).contains($0.rect.height)
    }
    var column: (rect: Rect, isMenu: Bool, count: Int)?
    for anchor in rows {
        let near = rows.filter {
            abs($0.rect.left - anchor.rect.left) <= 48 && abs($0.rect.right - anchor.rect.right) <= 64
        }
        let all = near.reduce(anchor.rect) { union($0, $1.rect) }
        let isMenu = near.contains { $0.hasFocus || $0.role == "menu" || $0.role == "item" }
        // Prefer right/center-anchored popups (like YouTube Accounts on right side) over a fixed left nav bar,
        // unless the cluster explicitly contains menu/item rows or focused elements.
        let isSidebar = all.left <= win.left + 32 && !isMenu
        guard near.count >= 4, all.bottom - all.top >= 160, all.right - all.left <= 480, !isSidebar else { continue }
        if let best = column, (isMenu ? 1 : 0, near.count) <= (best.isMenu ? 1 : 0, best.count) { continue }
        column = (all, isMenu, near.count)
    }
    if let column { return (middle(column.rect), "popup_column") }

    // 4. Focused control inside a dropdown/list below the top bar
    if let focused = snap.nodes.first(where: {
        $0.hasFocus && !$0.rect.isEmpty && $0.rect.top > chromeBottom && ["menu", "list", "item", "combo"].contains($0.role)
    }) { return (point(focused.center), "focused_list") }

    return (point(win.center), "window_center")
}
