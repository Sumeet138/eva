// Eva 3 Phase 2 adaptive change-driven settle detector.
// Replaces static post-action sleeps with meaningful UIA delta checks that ignore
// periodic ticking clocks, playback counters, and blinking cursors.

import EvaAccessibility
import EvaCore

/// Returns true when a UIA text/name value is purely a ticking clock or media timestamp
/// (e.g. `12:34`, `12:34:56`, `1:05 PM`, `04:19 / 12:00`), so settle watchers ignore it.
public func isClockLikeText(_ s: String) -> Bool {
    let t = s.trimmed()
    if t.isEmpty || t.utf8.count > 24 { return false }
    let parts = t.asciiLowercased()
        .replacingText("am", with: "")
        .replacingText("pm", with: "")
        .replacingText("/", with: " ")
        .replacingText("-", with: " ")
        .splitWhitespace()
    return !parts.isEmpty && parts.allSatisfy { part in
        let segments = part.utf8.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
        return (2...3).contains(segments.count) && segments.allSatisfy { segment in
            (1...2).contains(segment.count)
                && segment.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        }
    }
}

private func nodeSignature(_ n: UiNode) -> String? {
    let value = n.isProtected ? "[P]" : n.value ?? ""
    if !n.isInteractive && isClockLikeText(n.name) && (value.isEmpty || isClockLikeText(value)) { return nil }
    let filtered = isClockLikeText(value) ? "" : value.trimmed()
    return "\(n.role)|\(n.name.trimmed())|\(filtered)|\(n.state ?? "")|\(n.hasFocus ? 1 : 0)"
}

/// Returns true when `curr` differs meaningfully from `prev` (window switch, added/removed
/// interactive controls, focus/state/value changes — ignoring pure ticking clock updates).
public func hasMeaningfulUiChange(_ prev: UiSnapshot, _ curr: UiSnapshot) -> Bool {
    prev.window.hwnd != curr.window.hwnd || prev.window.title != curr.window.title
        || prev.nodes.compactMap(nodeSignature) != curr.nodes.compactMap(nodeSignature)
}
