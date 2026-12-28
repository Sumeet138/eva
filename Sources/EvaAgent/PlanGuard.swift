// Eva 3 Phase 2 execution guards for cheap, low-reasoning models (`GPT-6 Luna Low`,
// `Gemini Helium Low`):
// - Per-step lightweight local assertions (`expect_text`, `expect_focus`, `expect_window`,
//   `expect_dialog_gone`) that halt multi-step plans immediately on failure or modal surprises.
// - Quick-click pipelining between consecutive numbered element clicks (skipping full
//   screenshots & full UIA re-walks once UIA settles).
// - Window-pinned stream guard pausing queued stream steps across window switches.
// - Speculative first-press candidate scoring & risk prefetch while the planner streams.

import EvaAccessibility
import EvaCore
import EvaProviders

public struct StepExpectation: Equatable, Sendable {
    public var expectText: String?
    public var expectFocus: String?
    public var expectWindow: String?
    public var expectDialogGone: Bool

    public init(
        expectText: String? = nil, expectFocus: String? = nil, expectWindow: String? = nil,
        expectDialogGone: Bool = false
    ) {
        self.expectText = expectText
        self.expectFocus = expectFocus
        self.expectWindow = expectWindow
        self.expectDialogGone = expectDialogGone
    }

    public static func fromStep(_ step: PlannedStep) -> StepExpectation {
        func field(_ key: String) -> String? {
            guard let text = step.args[key]?.stringValue?.trimmed(), !text.isEmpty else { return nil }
            return text
        }
        return StepExpectation(
            expectText: field("expect_text"), expectFocus: field("expect_focus"),
            expectWindow: field("expect_window"),
            expectDialogGone: step.args["expect_dialog_gone"]?.boolValue ?? false)
    }

    public var isEmpty: Bool {
        expectText == nil && expectFocus == nil && expectWindow == nil && !expectDialogGone
    }
}

public enum PlanStepVerdict: Equatable, Sendable {
    case `continue`
    case halt(reason: String)
}

private func normLoose(_ s: String) -> String {
    s.splitWhitespace().joined(separator: " ").asciiLowercased()
}

/// Detects newly appeared browser Downloads flyouts (Edge, Chrome, Brave, Dia) that pop up
/// over the right/top of the page after a file download click and occlude adjacent icons.
public func hasBrowserDownloadsPopup(_ snap: UiSnapshot) -> Bool {
    guard isBrowserProcess(snap.window.processName) else { return false }
    return snap.nodes.contains { n in
        let low = n.name.trimmed().asciiLowercased()
        let isPopupPhrase = [
            "recent download history", "downloads hub", "open file", "show in folder", "see more downloads", "keep",
            "keep file",
        ].contains(low)
            || (low.startsWith("open ") && low.endsWith(".pdf"))
            || low.containsText("downloads popup")
            || low.containsText("recent downloads")
        let isDownloadsOverlay = low == "downloads"
            && ([.dialog, .sheet, .menu].contains(n.layer) || ["win", "pane", "group", "dialog"].contains(n.role))
        return isPopupPhrase || isDownloadsOverlay
    }
}

/// True when clicking `step` can trigger a file download flyout, open a dropdown/menu,
/// or hit an unlabeled/coordinate browser icon that must be observed before continuing a batch.
public func isDownloadOrPopupTrigger(_ step: PlannedStep, _ snap: UiSnapshot?) -> Bool {
    if step.tool != "click" { return false }
    let isBrowser = snap.map { isBrowserProcess($0.window.processName) } ?? false
    let id = step.args["id"]?.stringValue
    let name = step.args["name"]?.stringValue
    let hasXYOnly = id == nil && name == nil && step.args["x"] != nil
    if isBrowser && hasXYOnly { return true }

    func isTrigger(_ text: String) -> Bool {
        let low = text.asciiLowercased()
        return [
            "download", "baixar", "export", "pdf", "save", "salvar", "arquivo", "anexo", "dropdown",
            "select", "selecionar", "menu", "year", "ano",
        ].contains { low.containsText($0) }
    }
    if let name, isTrigger(name) { return true }
    guard let node = snap?.findNode(id: id, name: name) else { return false }
    if ["combo", "menu"].contains(node.role) || isTrigger(node.name) || isTrigger(node.help ?? "") { return true }
    // Unnamed icon buttons/links inside a browser (e.g. small table download icons)
    return isBrowser && node.name.trimmed().isEmpty && ["btn", "link", "img"].contains(node.role)
}

/// Evaluates whether a multi-step plan should continue after `step` executed.
/// Halts immediately if a new modal/dialog/Downloads flyout appeared unexpectedly or an assertion failed.
public func verifyStepPostcondition(
    _ step: PlannedStep, before: UiSnapshot?, after: UiSnapshot, isFinalStep: Bool
) -> PlanStepVerdict {
    func has(_ snap: UiSnapshot?, _ layers: [UiLayer?]) -> Bool {
        snap?.nodes.contains { layers.contains($0.layer) } ?? false
    }
    let hasDialog = has(after, [.dialog, .sheet])
    if !has(before, [.dialog, .sheet]) && hasDialog && !isFinalStep {
        return .halt(reason: "unexpected dialog or sheet appeared mid-plan")
    }
    if !(before.map(hasBrowserDownloadsPopup) ?? false) && hasBrowserDownloadsPopup(after) && !isFinalStep {
        return .halt(reason: "browser Downloads popup appeared over the page — press Escape to dismiss it and re-inspect live positions before clicking remaining icons")
    }
    if !has(before, [.menu]) && has(after, [.menu]) && !isFinalStep && step.tool == "click" {
        return .halt(reason: "dropdown/menu popup opened mid-plan — inspect its visible options (and scroll up/down inside it if needed) before acting")
    }

    let expected = StepExpectation.fromStep(step)
    if expected.isEmpty { return .continue }

    if expected.expectDialogGone && hasDialog {
        return .halt(reason: "expected dialog to close, but dialog is still visible")
    }

    if let window = expected.expectWindow {
        let q = window.asciiLowercased()
        if !after.window.title.asciiLowercased().containsText(q)
            && !after.window.processName.asciiLowercased().containsText(q) {
            return .halt(reason: "expected window matching '\(window)', active window is '\(after.window.title)'")
        }
    }

    if let focus = expected.expectFocus {
        let q = focus.asciiLowercased()
        let matched = after.nodes.contains { n in
            n.hasFocus
                && (n.name.asciiLowercased().containsText(q) || n.role.equalsIgnoringASCIICase(q)
                    || n.id.equalsIgnoringASCIICase(q))
        }
        if !matched { return .halt(reason: "expected focused control matching '\(focus)'") }
    }

    if let text = expected.expectText {
        let strict = isFinalStep || step.tool != "type_text"
        let normalize: (String) -> String = strict ? { $0.asciiLowercased() } : normLoose
        let needle = normalize(text)
        let matched = after.nodes.contains { n in
            normalize(n.name).containsText(needle) || (n.value.map { normalize($0).containsText(needle) } ?? false)
        }
        if !matched { return .halt(reason: "expected text '\(text)' not present after \(step.tool)") }
    }
    return .continue
}

/// Returns true when consecutive numbered clicks in the same window can pipeline cleanly
/// without an intermediate full screenshot or full UIA tree walk (openSkydive quick-click mode).
public func canQuickClickNext(_ current: PlannedStep, _ next: PlannedStep, activeWindow: UiSnapshot?) -> Bool {
    if current.tool != "click" || next.tool != "click" { return false }
    func hasTarget(_ s: PlannedStep) -> Bool {
        ["id", "name"].contains { s.args[$0]?.stringValue?.trimmed().isEmpty == false }
    }
    if !hasTarget(current) || !hasTarget(next) { return false }
    if !StepExpectation.fromStep(current).isEmpty { return false }
    // Never quick-click past a download icon, dropdown, or unnamed browser icon —
    // Edge/Chrome Downloads flyouts or shifting table rows can cover the next click!
    if isDownloadOrPopupTrigger(current, activeWindow) { return false }
    // Never quick-click a protected field.
    func target(_ s: PlannedStep) -> StepTarget {
        stepTarget(s.tool, s.args, on: activeWindow, numbers: NumberOverlayStore())
    }
    let after = target(next)
    // The names on screen count, not only the ones in the plan.
    return !target(current).isConsequential && !after.isConsequential && after.node?.isProtected != true
}

/// True when `step` can open, close, or switch the foreground window.
public func stepCanChangeWindow(_ step: PlannedStep) -> Bool {
    switch step.tool {
    case "open_app", "open_url", "open_path", "focus_window", "window_control", "switch_tab":
        return true
    case "hotkey", "press", "key":
        return ["alt+tab", "alt+f4", "win", "cmd+tab", "ctrl+w", "ctrl+t", "cmd+w", "cmd+t"]
            .contains((step.args["keys"]?.stringValue ?? "").asciiLowercased())
    default:
        return false
    }
}

/// Freefall-style window-pinned stream guard: once a window-changing step executes,
/// downstream streamed UI steps must hold until a fresh observation confirms the destination.
public struct WindowPinnedStreamGuard: Sendable {
    public private(set) var pinnedHwnd: Int
    private var awaitingWindowRefresh = false

    public init(hwnd: Int = 0) { pinnedHwnd = hwnd }

    public mutating func noteDispatched(_ step: PlannedStep) {
        if stepCanChangeWindow(step) { awaitingWindowRefresh = true }
    }

    public mutating func onFreshObservation(_ newHwnd: Int) {
        pinnedHwnd = newHwnd
        awaitingWindowRefresh = false
    }

    public func shouldHoldStreamStep(_ step: PlannedStep) -> Bool {
        awaitingWindowRefresh && !["inspect", "screenshot", "wait", "done"].contains(step.tool)
    }
}

/// Pre-evaluated speculative candidate for the first press of a task (Freefall `first_press.py`).
public struct FirstPressPrefetch: Equatable, Sendable {
    public var elementId: String
    public var name: String
    public var role: String
    public var rect: Rect
    public var isConsequential: Bool
    public var isProtected: Bool

    public init(
        elementId: String, name: String, role: String, rect: Rect, isConsequential: Bool, isProtected: Bool
    ) {
        self.elementId = elementId
        self.name = name
        self.role = role
        self.rect = rect
        self.isConsequential = isConsequential
        self.isProtected = isProtected
    }
}

private let stopWords: Set<String> = [
    "a", "an", "the", "to", "of", "in", "on", "for", "and", "or", "my", "this", "that", "it",
    "is", "be", "click", "press", "tap", "hit", "open", "please", "can", "you",
]

private func contentWords(_ text: String) -> Set<String> {
    Set(text.unicodeScalars.split { !$0.isAlphanumeric }.map { String($0).asciiLowercased() })
        .subtracting(stopWords)
}

/// Deterministically guesses the single pressable element whose name best matches `task`
/// so the execution gate can pre-compute its safety risk with 0 ms overhead while the model thinks.
/// Returns `nil` if no control matches or if two controls tie for top score.
public func guessFirstPress(_ task: String, _ snap: UiSnapshot) -> FirstPressPrefetch? {
    let spoken = contentWords(task)
    if spoken.isEmpty { return nil }
    let scored = snap.nodes.lazy
        .filter {
            $0.isEnabled && !$0.name.trimmed().isEmpty
                && ["btn", "link", "tab", "menu", "chk", "rad", "item"].contains($0.role)
        }
        .prefix(32)
        .map { (score: spoken.intersection(contentWords($0.name)).count, node: $0) }
        .filter { $0.score > 0 }
    guard let top = scored.map(\.score).max() else { return nil }
    let winners = scored.filter { $0.score == top }
    guard winners.count == 1, let best = winners.first?.node else { return nil }
    return FirstPressPrefetch(
        elementId: best.id, name: best.name, role: best.role, rect: best.rect,
        isConsequential: isConsequentialStep("click", ["id": .string(best.id), "name": .string(best.name)]),
        isProtected: best.isProtected)
}
