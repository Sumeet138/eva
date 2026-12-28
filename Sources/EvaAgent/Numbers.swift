// Eva 3 Phase 3 zero-LLM `"Show numbers"` / `"Click number 7"` voice command engine
// (inspired by OpenDive `numbers.js`). Executes numbered control clicks in <20 ms locally.

import EvaAccessibility
import EvaCore
import EvaDesktop
import Foundation

public let numberOverlayTTL = Duration.seconds(20)

public enum NumberVoiceCommand: Equatable, Sendable {
    case show
    case hide
    case click(Int)
    /// Malformed or out-of-range number selection while numbers are active: cancel cleanly
    /// without guessing or forwarding to a model.
    case invalid
}

private let ones = [
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
    "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
]
private let tens = ["twenty": 20, "thirty": 30, "forty": 40]

private func parseNumberToken(_ raw: Substring) -> Int? {
    func inRange(_ n: Int) -> Int? { (1...maxSomBadges).contains(n) ? n : nil }
    let clean = String(raw.trimmed().trimmingScalarsStart { $0 == "#" })
        .replacingText("-", with: " ")
        .asciiLowercased()
    if let n = Int(clean) { return inRange(n) }
    if let n = ones.firstIndex(of: clean) { return inRange(n) }
    let parts = clean.splitWhitespace()
    guard let first = parts.first, let ten = tens[first] else { return nil }
    switch parts.count {
    case 1: return inRange(ten)
    case 2:
        guard let unit = ones.firstIndex(of: parts[1]), (1...9).contains(unit) else { return nil }
        return inRange(ten + unit)
    default: return nil
    }
}

/// Parses spoken/typed number commands locally. Returns `nil` for normal commands unrelated
/// to number badges.
public func parseNumberCommand(_ input: String, overlayActive: Bool) -> NumberVoiceCommand? {
    let clean = input.trimmed()
        .trimmingScalarsEnd { [".", "!", "?", ","].contains($0) }
        .asciiLowercased()
    let text = (clean.strippingPrefix("please ") ?? clean[...]).trimmed()

    if ["show numbers", "show the numbers", "number controls"].contains(text) { return .show }
    if ["hide numbers", "hide the numbers", "clear numbers"].contains(text) { return .hide }
    var prefixes = ["click number ", "press number ", "tap number ", "click #"]
    if overlayActive { prefixes += ["click ", "press ", "number "] }
    if let arg = prefixes.lazy.compactMap({ text.strippingPrefix($0) }).first {
        return parseNumberToken(arg).map { .click($0) } ?? .invalid
    }
    if overlayActive && ["click", "click number", "number"].contains(text) { return .invalid }
    return nil
}

/// Builds up to `maxSomBadges` interactive candidates from a `UiSnapshot`.
public func buildSomCandidates(_ snap: UiSnapshot) -> [SomCandidate] {
    snap.nodes.lazy
        .filter { $0.isInteractive && $0.isEnabled && !$0.isProtected && !$0.rect.isEmpty }
        .prefix(maxSomBadges)
        .enumerated()
        .map { i, n in SomCandidate(index: i + 1, elementId: n.id, name: n.name, role: n.role, rect: n.rect) }
}

/// Stores the currently visible `"Show numbers"` overlay mapping with a strict 20s TTL.
public final class NumberOverlayStore: @unchecked Sendable {
    private let lock = NSLock()
    private var shown: (hwnd: Int, expires: ContinuousClock.Instant, items: [SomCandidate])?

    public init() {}

    public func set(_ hwnd: Int, _ items: [SomCandidate]) {
        lock.withLock { shown = (hwnd, .now + numberOverlayTTL, items) }
    }

    public func clear() { lock.withLock { shown = nil } }

    public var isActive: Bool { lock.withLock { live() != nil } }

    public func resolve(_ index: Int) -> (hwnd: Int, candidate: SomCandidate)? {
        lock.withLock {
            guard let shown = live(), let item = shown.items.first(where: { $0.index == index }) else { return nil }
            return (shown.hwnd, item)
        }
    }

    /// Forgets the badges once they expire. Call with the lock held.
    private func live() -> (hwnd: Int, expires: ContinuousClock.Instant, items: [SomCandidate])? {
        if let shown, .now >= shown.expires { self.shown = nil }
        return shown
    }
}
