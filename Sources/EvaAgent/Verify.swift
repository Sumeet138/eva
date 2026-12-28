// Workflow verification predicates and non-blocking background verification tracker
// with strict scene-generation fencing (EVA2.md §Desktop / MiniSkydive).

import EvaAccessibility
import EvaCore
import Foundation

public struct VerificationCheck: Equatable, Sendable {
    public var state: VerificationState
    public var evidence: String
    public var needsEscalation: Bool

    public init(state: VerificationState, evidence: String, needsEscalation: Bool) {
        self.state = state
        self.evidence = evidence
        self.needsEscalation = needsEscalation
    }

    public static func verified(_ evidence: String) -> Self {
        Self(state: .verified, evidence: evidence, needsEscalation: false)
    }

    public static func checking(_ evidence: String) -> Self {
        Self(state: .checking, evidence: evidence, needsEscalation: true)
    }

    public static func uncertain(_ evidence: String) -> Self {
        Self(state: .uncertain, evidence: evidence, needsEscalation: true)
    }

    public static func blocked(_ evidence: String) -> Self {
        Self(state: .blocked, evidence: evidence, needsEscalation: false)
    }
}

/// Verifies YouTube channel's Popular tab is actively selected and results belong to `channelHint`.
public func verifyYoutubePopular(_ snap: UiSnapshot, channelHint: String) -> VerificationCheck {
    let channel = channelHint.trimmed().asciiLowercased()
    let channelPresent = channel.isEmpty
        || snap.window.title.asciiLowercased().containsText(channel)
        || snap.nodes.contains { $0.name.asciiLowercased().containsText(channel) }
    let popularSelected = snap.nodes.contains { n in
        let name = n.name.trimmed().asciiLowercased()
        guard name == "popular" || name.startsWith("popular "), let state = n.state else { return false }
        return state.containsText("selected") || state.containsText("checked")
    }

    if !channelPresent {
        return .checking("Channel '\(channelHint)' not yet visible on current YouTube page.")
    }
    if !popularSelected {
        return .checking("Popular sort chip is not selected yet (do not substitute Latest).")
    }
    return .verified("Popular tab selected on \(channelHint.isEmpty ? "YouTube" : channelHint) channel.")
}

/// Verifies WhatsApp displays BOTH the expected chat header AND a writable message composer
/// (never mistaking the sidebar chat-search box for the message composer!).
public func verifyWhatsappChatReady(_ snap: UiSnapshot, contactHint: String) -> VerificationCheck {
    let contact = contactHint.trimmed().asciiLowercased()
    let height = Float(max(snap.window.rect.height, 1))
    /// How far down the window a node sits, from 0 to 1.
    func depth(_ n: UiNode) -> Float { Float(n.center.y - snap.window.rect.top) / height }

    let headerOk = contact.isEmpty
        || snap.nodes.contains { $0.name.asciiLowercased().containsText(contact) && depth($0) <= 0.35 }
    guard headerOk else {
        return .checking("Expected WhatsApp chat header '\(contactHint)' not confirmed yet.")
    }
    let composer = snap.nodes.first { n in
        guard n.isEnabled, ["edit", "combo"].contains(n.role) else { return false }
        let low = n.name.asciiLowercased()
        if low.containsText("search") || low.containsText("address") { return false }
        return low.containsText("type a message") || low.containsText("message") || depth(n) >= 0.55
    }
    guard let composer else {
        return .checking("Chat header visible, but writable message composer is missing; run targeted UIA query.")
    }
    return .verified("WhatsApp chat '\(contactHint)' header and writable composer (\(composer.id)) are both ready.")
}

/// Verifies that an input field holds the intended value directly from UIA (0 screenshots!).
public func verifyFieldValue(_ snap: UiSnapshot, id: String?, name: String?, expected: String) -> VerificationCheck {
    guard let node = snap.findNode(id: id, name: name) else {
        return .uncertain("Target input control is no longer visible in UIA.")
    }
    let want = expected.trimmed()
    if let value = node.value {
        return value.containsText(want)
            ? .verified("Verified field '\(node.name)' contains expected text (\(want.scalarCount) chars).")
            : .checking("Field '\(node.name)' value '\(value)' does not yet match expected '\(want)'.")
    }
    if node.name.containsText(want) { return .verified("Verified control text contains '\(want)'.") }
    return .uncertain("Control '\(node.name)' does not expose ValuePattern readback; inspect region if confirmation is required.")
}

/// Verifies an app or URL launch by inspecting process name, window title, or browser document URL.
public func verifyLaunchEffect(_ snap: UiSnapshot, expectedNeedle: String) -> VerificationCheck {
    let needle = expectedNeedle.trimmed().asciiLowercased()
    if needle.isEmpty { return .verified("Window observed.") }
    func matches(_ text: String) -> Bool { text.asciiLowercased().containsText(needle) }
    if matches(snap.window.title) || matches(snap.window.processName)
        || snap.nodes.contains(where: { $0.role == "doc" && $0.value.map(matches) == true }) {
        return .verified("Verified active destination '\(snap.window.title)' (\(snap.window.processName)).")
    }
    return .checking("Destination '\(expectedNeedle)' not active yet (currently '\(snap.window.title)').")
}

/// Fast local geometric verification for Excalidraw/Paint drawings separating input delivery
/// from expensive aesthetic visual review (EVA2.md §Why start here / §Desktop).
public func verifyCanvasGeometryDelta(changedTiles: Int, globalMad: Float) -> VerificationCheck {
    let mad = String(format: "%.1f", Double(globalMad))
    if changedTiles >= 2 || globalMad >= 2.8 {
        return .verified("Canvas geometry changed (\(changedTiles) tiles, MAD=\(mad)); eligible for async quality review.")
    }
    return .uncertain("Minimal canvas pixel delta (\(changedTiles) tiles, MAD=\(mad)); verify focus/tool selection.")
}

public enum ReviewApplyResult: Equatable, Sendable {
    case accepted
    case discardedStale(reviewGen: UInt64, currentGen: UInt64)
}

/// Tracks asynchronous verification state & scene generations so expensive visual checks
/// run without blocking unrelated tasks, and stale reviews from an older generation can
/// NEVER amend a newer drawing or approve a different target!
/// Share one instance.
public final class VerificationTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var targetHwnd = 0
    private var sceneGeneration: UInt64 = 0
    private var state = VerificationState.executed
    private var lastEvidence = ""
    private var executionMs: UInt64 = 0
    private var verificationMs: UInt64 = 0

    public init() {}

    /// Bumps the scene generation whenever a mutating action runs on `targetHwnd`, immediately
    /// invalidating any older in-flight background review.
    @discardableResult
    public func noteSceneMutated(targetHwnd: Int, execMs: UInt64) -> UInt64 {
        lock.withLock {
            self.targetHwnd = targetHwnd
            sceneGeneration = saturatingAdd(sceneGeneration, 1)
            state = .executed
            executionMs = saturatingAdd(executionMs, execMs)
            return sceneGeneration
        }
    }

    /// Marks background visual verification as in progress for `(targetHwnd, sceneGen)`.
    public func beginBackgroundCheck(targetHwnd: Int) -> (hwnd: Int, sceneGen: UInt64) {
        lock.withLock {
            self.targetHwnd = targetHwnd
            state = .checking
            return (targetHwnd, sceneGeneration)
        }
    }

    /// Applies the result of a background visual review ONLY if both `targetHwnd` and
    /// `sceneGeneration` still match the live scene!
    @discardableResult
    public func completeBackgroundCheck(
        reviewHwnd: Int, reviewGen: UInt64, state: VerificationState, evidence: String, elapsedMs: UInt64
    ) -> ReviewApplyResult {
        lock.withLock {
            if reviewGen != sceneGeneration || (reviewHwnd != 0 && reviewHwnd != targetHwnd) {
                return .discardedStale(reviewGen: reviewGen, currentGen: sceneGeneration)
            }
            self.state = state
            lastEvidence = evidence
            verificationMs = saturatingAdd(verificationMs, elapsedMs)
            return .accepted
        }
    }

    public func snapshot() -> (state: VerificationState, executionMs: UInt64, verificationMs: UInt64, evidence: String) {
        lock.withLock { (state, executionMs, verificationMs, lastEvidence) }
    }
}

private func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? .max : sum
}
