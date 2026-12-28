// Single Desktop Execution Gate (EVA2.md §3 & §4).
//
// Enforces strict safety & freshness invariants right before EVERY desktop action:
// - Cancel-generation fencing (late responses from old generations can NEVER act)
// - `(runId, planRevision, seq)` deduplication (streamed actions are NEVER replayed on final echo)
// - Provider readiness gating (unknown/failed readiness holds desktop actions)
// - Navigation invalidation barrier (element IDs from before navigation cannot dispatch until DOM refreshes)
// - Window & target-identity binding checks
// - Consequential-action authorization and zero-auto-retry protection (Send / Post / Purchase / Delete)

import EvaCore
import EvaProviders

public struct ActionKey: Hashable, Sendable {
    public var runId: String
    public var planRevision: UInt64
    public var seq: UInt64

    public init(runId: String, planRevision: UInt64, seq: UInt64) {
        self.runId = runId
        self.planRevision = planRevision
        self.seq = seq
    }
}

public struct WindowBinding: Equatable, Sendable {
    public var hwnd: Int
    public var processName: String
    public var title: String

    public init(hwnd: Int, processName: String, title: String) {
        self.hwnd = hwnd
        self.processName = processName
        self.title = title
    }

    /// Fields that are unknown on either side do not count as a mismatch.
    public func matches(_ current: WindowBinding) -> Bool {
        func same(_ a: String, _ b: String) -> Bool { a.isEmpty || b.isEmpty || a.equalsIgnoringASCIICase(b) }
        if hwnd != 0 && current.hwnd != 0 && hwnd != current.hwnd { return false }
        return same(processName, current.processName) && same(title, current.title)
    }
}

/// Every field is spelled out at the call site on purpose: a forgotten one would weaken the gate.
public struct DispatchCheck: Sendable {
    public var key: ActionKey
    public var actionCancelGeneration: UInt64
    public var currentCancelGeneration: UInt64
    public var actionDomGeneration: UInt64
    public var providerReady: Bool
    public var tool: String
    public var args: JSONValue
    public var boundWindow: WindowBinding?
    public var currentWindow: WindowBinding?
    /// Standalone explicit user authorization for this exact consequential action & target.
    public var consequentialAuthorized: Bool
    /// The control the step really touches sends, buys or deletes, whatever `args` say. See `stepTarget`.
    public var targetIsConsequential = false

    public init(
        key: ActionKey, actionCancelGeneration: UInt64, currentCancelGeneration: UInt64, actionDomGeneration: UInt64,
        providerReady: Bool, tool: String, args: JSONValue, boundWindow: WindowBinding?,
        currentWindow: WindowBinding?, consequentialAuthorized: Bool
    ) {
        self.key = key
        self.actionCancelGeneration = actionCancelGeneration
        self.currentCancelGeneration = currentCancelGeneration
        self.actionDomGeneration = actionDomGeneration
        self.providerReady = providerReady
        self.tool = tool
        self.args = args
        self.boundWindow = boundWindow
        self.currentWindow = currentWindow
        self.consequentialAuthorized = consequentialAuthorized
    }
}

public enum GateVerdict: Equatable, Sendable {
    case allow
    case rejectStaleGeneration(expected: UInt64, got: UInt64)
    case rejectDuplicate(ActionKey)
    case holdReadinessUnknown
    case holdNavigationBarrier(reason: String)
    case rejectWindowChanged(expected: String, actual: String)
    case holdAuthorizationRequired(reason: String)
    case holdUncertainDelivery(reason: String)
}

public struct GateStats: Equatable, Sendable {
    public var allowed = 0
    public var staleRejected = 0
    public var duplicateRejected = 0
    public var unauthorizedBlocked = 0
    public var navigationHeld = 0
    public var windowMismatchRejected = 0

    public init() {}
}

/// Owns dispatch authorization, deduplication, generation fencing, and navigation barriers
/// for all local, streamed, and buffered desktop actions.
public struct ExecutionGate: Sendable {
    public private(set) var planRevision: UInt64 = 0
    public private(set) var domGeneration: UInt64 = 0
    public private(set) var stats = GateStats()
    private var navDirty = false
    private var executedKeys: Set<ActionKey> = []
    private var attemptedConsequential: Set<String> = []
    /// The state before the last allowed action.
    private var undo: (key: ActionKey, navDirty: Bool, executed: Set<ActionKey>, attempted: Set<String>)?

    public init() {}

    @discardableResult
    public mutating func nextPlanRevision() -> UInt64 {
        planRevision += 1
        return planRevision
    }

    /// Call whenever a fresh UIA DOM snapshot has been captured after a navigation.
    public mutating func noteDomRefreshed() {
        domGeneration += 1
        navDirty = false
    }

    /// Call immediately when Stop/Cancel fires to discard navigation state for aborted work.
    public mutating func onCancel() {
        navDirty = false
        planRevision += 1
    }

    /// Checks whether an action with `(runId, planRevision, seq)` was already dispatched
    /// (used to skip re-executing streamed steps when the final turn response finishes!).
    public func alreadyExecuted(_ key: ActionKey) -> Bool { executedKeys.contains(key) }

    /// Takes back the last commit because the action never started, so the same step can be planned again.
    public mutating func withdraw(_ key: ActionKey) {
        guard let undo, undo.key == key else { return }
        (navDirty, executedKeys, attemptedConsequential) = (undo.navDirty, undo.executed, undo.attempted)
        self.undo = nil
    }

    /// Evaluates every pre-dispatch invariant in strict priority order.
    public mutating func checkAndCommit(_ req: DispatchCheck) -> GateVerdict {
        // 1. Cancel-generation fencing (highest priority — late responses from old generations CANNOT act)
        if req.actionCancelGeneration != req.currentCancelGeneration {
            stats.staleRejected += 1
            return .rejectStaleGeneration(expected: req.currentCancelGeneration, got: req.actionCancelGeneration)
        }

        // 2. Deduplication by (runId, planRevision, seq)
        if executedKeys.contains(req.key) {
            stats.duplicateRejected += 1
            return .rejectDuplicate(req.key)
        }

        // 3. Provider readiness contract: hold desktop actions if readiness is unknown
        if !req.providerReady { return .holdReadinessUnknown }

        // 4. Window identity guard (e.g. user switched WhatsApp chats or sandbox lost focus)
        if let bound = req.boundWindow, let current = req.currentWindow, !bound.matches(current) {
            stats.windowMismatchRejected += 1
            return .rejectWindowChanged(
                expected: "\(bound.title) (\(bound.processName))",
                actual: "\(current.title) (\(current.processName))")
        }

        // 5. Navigation barrier: element IDs from before a navigation are stale!
        let usesElementId = req.args["id"]?.stringValue?.trimmed().isEmpty == false
        if usesElementId && (navDirty || req.actionDomGeneration < domGeneration) {
            stats.navigationHeld += 1
            return .holdNavigationBarrier(
                reason: "A prior navigation invalidated old UIA element IDs; refresh DOM before clicking.")
        }

        // 6. Consequential action authorization + zero-auto-retry protection
        let isWritten = isConsequentialStep(req.tool, req.args)
        if (isWritten || req.targetIsConsequential) && !req.consequentialAuthorized {
            stats.unauthorizedBlocked += 1
            return .holdAuthorizationRequired(
                reason: "Consequential action '\(req.tool)' requires explicit authorization and verified target binding.")
        }
        let before = (key: req.key, navDirty: navDirty, executed: executedKeys, attempted: attemptedConsequential)
        // An element ID means another control on every screen, so only a step that names its target is recognised here.
        if isWritten {
            let signature = "\(req.key.runId):\(req.boundWindow?.title ?? ""):\(req.tool):\(req.args.jsonString)"
            if !attemptedConsequential.insert(signature).inserted {
                stats.duplicateRejected += 1
                return .holdUncertainDelivery(
                    reason: "This send/post/delete action was already dispatched; inspect visible evidence instead of auto-retrying.")
            }
        }

        // Commit dispatch key & mark navigation barrier if this action navigates
        undo = before
        executedKeys.insert(req.key)
        if isNavigationTool(req.tool) { navDirty = true }
        stats.allowed += 1
        return .allow
    }
}
