// Structured TaskRecord, pending draft slots, target/window binding, and 5-view
// application-level session state (EVA2.md §Voice & Memory / MiniSkydive / Skydive-Neo).

import EvaCore
import Foundation

public struct UtteranceRecord: Codable, Equatable, Sendable {
    public var session: UInt64?
    public var utterance: UInt64?
    public var revision: UInt64
    public var text: String
    public var rawTranscript: String?
    public var isFinal: Bool

    public init(
        session: UInt64?, utterance: UInt64?, revision: UInt64, text: String, rawTranscript: String?, isFinal: Bool
    ) {
        self.session = session
        self.utterance = utterance
        self.revision = revision
        self.text = text
        self.rawTranscript = rawTranscript
        self.isFinal = isFinal
    }

    private enum CodingKeys: String, CodingKey {
        case session, utterance, revision, text
        case rawTranscript = "raw_transcript"
        case isFinal = "is_final"
    }

    // Written by hand so a missing optional is written as `null`.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(session, forKey: .session)
        try c.encode(utterance, forKey: .utterance)
        try c.encode(revision, forKey: .revision)
        try c.encode(text, forKey: .text)
        try c.encode(rawTranscript, forKey: .rawTranscript)
        try c.encode(isFinal, forKey: .isFinal)
    }
}

public enum DraftKind: String, Codable, Sendable {
    case message, comment, email, text

    /// The debug name, which the prompt uses.
    var debugName: String {
        switch self {
        case .message: "Message"
        case .comment: "Comment"
        case .email: "Email"
        case .text: "Text"
        }
    }
}

/// Holds an explicit pending draft attached to a specific bound target/conversation.
/// Supports open empty slots (e.g. `"Comment..."` + pause -> `"Good video."`) so the
/// dictated words fill the draft verbatim instead of starting a new unrelated task.
public struct DraftSlot: Codable, Equatable, Sendable {
    public var kind: DraftKind
    public var text: String?
    public var targetIdentity: String
    public var composerId: String?
    public var awaitingBody: Bool
    public var authorizedToSend: Bool
    public var heldByUser: Bool

    public init(
        kind: DraftKind, text: String?, targetIdentity: String, composerId: String? = nil, awaitingBody: Bool = false,
        authorizedToSend: Bool = false, heldByUser: Bool = false
    ) {
        self.kind = kind
        self.text = text
        self.targetIdentity = targetIdentity
        self.composerId = composerId
        self.awaitingBody = awaitingBody
        self.authorizedToSend = authorizedToSend
        self.heldByUser = heldByUser
    }

    private enum CodingKeys: String, CodingKey {
        case kind, text
        case targetIdentity = "target_identity"
        case composerId = "composer_id"
        case awaitingBody = "awaiting_body"
        case authorizedToSend = "authorized_to_send"
        case heldByUser = "held_by_user"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(text, forKey: .text)
        try c.encode(targetIdentity, forKey: .targetIdentity)
        try c.encode(composerId, forKey: .composerId)
        try c.encode(awaitingBody, forKey: .awaitingBody)
        try c.encode(authorizedToSend, forKey: .authorizedToSend)
        try c.encode(heldByUser, forKey: .heldByUser)
    }
}

public struct TargetBinding: Codable, Equatable, Sendable {
    public var windowHwnd: Int
    public var processName: String
    public var windowTitle: String
    /// Specific conversation header, channel name, or document title (e.g. "Ahmed", "Niko Omilana").
    public var entityIdentity: String
    public var valid: Bool

    public init(windowHwnd: Int, processName: String, windowTitle: String, entityIdentity: String, valid: Bool) {
        self.windowHwnd = windowHwnd
        self.processName = processName
        self.windowTitle = windowTitle
        self.entityIdentity = entityIdentity
        self.valid = valid
    }

    private enum CodingKeys: String, CodingKey {
        case valid
        case windowHwnd = "window_hwnd"
        case processName = "process_name"
        case windowTitle = "window_title"
        case entityIdentity = "entity_identity"
    }

    public func toWindowBinding() -> WindowBinding {
        WindowBinding(hwnd: windowHwnd, processName: processName, title: windowTitle)
    }

    public func matchesLive(currentHwnd: Int, currentEntity: String?) -> Bool {
        if !valid { return false }
        if windowHwnd != 0 && currentHwnd != 0 && windowHwnd != currentHwnd { return false }
        if entityIdentity.isEmpty { return true }
        guard let live = currentEntity?.trimmed(), !live.isEmpty else { return false }
        return live.equalsIgnoringASCIICase(entityIdentity.trimmed())
    }
}

public struct CommittedEffect: Codable, Equatable, Sendable {
    public var step: Int
    public var tool: String
    public var summary: String
    public var verification: VerificationState

    public init(step: Int, tool: String, summary: String, verification: VerificationState) {
        self.step = step
        self.tool = tool
        self.summary = summary
        self.verification = verification
    }
}

/// Exact screen-coordinate geometry of a shape recently drawn on a canvas/vector app
/// (Excalidraw, Figma, Paint, Slides, Miro, etc.) so follow-up connectors and z-order
/// edits ("put the circle behind the boxes") use exact pixel coordinates instead of
/// eyeballing downscaled screenshots.
public struct CanvasShapeRecord: Codable, Equatable, Sendable {
    public var kind: String
    public var left: Int
    public var top: Int
    public var right: Int
    public var bottom: Int
    public var label: String?

    public init(kind: String, left: Int, top: Int, right: Int, bottom: Int, label: String? = nil) {
        self.kind = kind
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
        self.label = label
    }

    public var center: (x: Int, y: Int) { ((left + right) / 2, (top + bottom) / 2) }
    public var leftMid: (x: Int, y: Int) { (left, center.y) }
    public var rightMid: (x: Int, y: Int) { (right, center.y) }
    public var topMid: (x: Int, y: Int) { (center.x, top) }
    public var bottomMid: (x: Int, y: Int) { (center.x, bottom) }
}

public enum SendAuthVerdict: Equatable, Sendable {
    case authorized(draftText: String, targetIdentity: String)
    case noDraftBound
    case heldByUser
    case targetInvalidated(expected: String, actual: String)
    case missingTargetBinding
}

/// Complete structured state for one active task (replaces ad-hoc last-utterance tracking).
public struct TaskRecord: Codable, Equatable, Sendable {
    public var id: String
    public var goal: String
    public var constraints: [String] = []
    public var sourceUtterances: [UtteranceRecord] = []
    public var dependencies: [String] = []
    public var boundTarget: TargetBinding?
    public var draft: DraftSlot?
    public var completedEffects: [CommittedEffect] = []
    public var canvasShapes: [CanvasShapeRecord] = []
    public var unresolvedSteps: [String] = []
    public var verificationState: VerificationState = .executed
    public var verificationEvidence: [String] = []

    private enum CodingKeys: String, CodingKey {
        case id, goal, constraints, dependencies, draft
        case sourceUtterances = "source_utterances"
        case boundTarget = "bound_target"
        case completedEffects = "completed_effects"
        case canvasShapes = "canvas_shapes"
        case unresolvedSteps = "unresolved_steps"
        case verificationState = "verification_state"
        case verificationEvidence = "verification_evidence"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        goal = try c.decode(String.self, forKey: .goal)
        constraints = try c.decode([String].self, forKey: .constraints)
        sourceUtterances = try c.decode([UtteranceRecord].self, forKey: .sourceUtterances)
        dependencies = try c.decode([String].self, forKey: .dependencies)
        boundTarget = try c.decodeIfPresent(TargetBinding.self, forKey: .boundTarget)
        draft = try c.decodeIfPresent(DraftSlot.self, forKey: .draft)
        completedEffects = try c.decode([CommittedEffect].self, forKey: .completedEffects)
        canvasShapes = c.contains(.canvasShapes) ? try c.decode([CanvasShapeRecord].self, forKey: .canvasShapes) : []
        unresolvedSteps = try c.decode([String].self, forKey: .unresolvedSteps)
        verificationState = try c.decode(VerificationState.self, forKey: .verificationState)
        verificationEvidence = try c.decode([String].self, forKey: .verificationEvidence)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(goal, forKey: .goal)
        try c.encode(constraints, forKey: .constraints)
        try c.encode(sourceUtterances, forKey: .sourceUtterances)
        try c.encode(dependencies, forKey: .dependencies)
        try c.encode(boundTarget, forKey: .boundTarget)
        try c.encode(draft, forKey: .draft)
        try c.encode(completedEffects, forKey: .completedEffects)
        try c.encode(canvasShapes, forKey: .canvasShapes)
        try c.encode(unresolvedSteps, forKey: .unresolvedSteps)
        try c.encode(verificationState, forKey: .verificationState)
        try c.encode(verificationEvidence, forKey: .verificationEvidence)
    }

    public static func fromUtterance(_ ev: SteerEvent) -> TaskRecord { TaskRecord(ev) }

    private init(_ ev: SteerEvent) {
        id = UUID().hyphenated
        goal = ev.text.trimmed()
        ingestUtterance(ev)
    }

    /// Merges an incoming utterance revision by `(session, utterance)` ID so partial updates
    /// NEVER create duplicate tasks, extracts hard constraints, and detects pending comment/message slots.
    public mutating func ingestUtterance(_ ev: SteerEvent) {
        let text = ev.text.trimmed()
        if text.isEmpty { return }

        // Deduplicate by (session, utterance) ID!
        if ev.session != nil, ev.utterance != nil,
           let i = sourceUtterances.firstIndex(where: { $0.session == ev.session && $0.utterance == ev.utterance }) {
            sourceUtterances[i].revision = max(ev.revision, sourceUtterances[i].revision + 1)
            sourceUtterances[i].text = text
            if let raw = ev.rawTranscript { sourceUtterances[i].rawTranscript = raw }
            if ev.isFinal { sourceUtterances[i].isFinal = true }
        } else {
            sourceUtterances.append(
                UtteranceRecord(
                    session: ev.session, utterance: ev.utterance, revision: ev.revision, text: text,
                    rawTranscript: ev.rawTranscript, isFinal: ev.isFinal))
        }

        // Append explicit dependency clauses ("And then open WhatsApp...")
        if ev.signal == .appendDependency {
            let dependency = stripDependencyLead(text)
            if !dependency.isEmpty && !dependencies.contains(where: { $0.equalsIgnoringASCIICase(dependency) }) {
                dependencies.append(dependency)
            }
        }

        goal = text
        extractConstraints(text)
        detectDraftIntent(text)
    }

    /// If an open empty draft slot is waiting for dictated words (e.g. `"Comment..."` + pause ->
    /// `"Good video."`), fills that exact slot verbatim and returns `true` so the harness NEVER
    /// misinterprets `"Good video."` as a new unrelated task or review!
    public mutating func tryFillPendingDraft(_ ev: SteerEvent) -> Bool {
        guard var slot = draft, slot.awaitingBody else { return false }
        let body = ev.text.trimmed()
        if body.isEmpty { return false }
        // Don't swallow explicit control commands into the draft body
        let low = body.trimmingScalarsEnd { [".", "!", "?"].contains($0) }.asciiLowercased()
        if [
            "stop", "cancel", "wait", "pause", "pause it", "wait, pause it", "what's left", "whats left",
            "scratch that", "never mind",
        ].contains(low) { return false }
        let exact = body.trimmingScalars { ["\"", "'", "“", "”", "‘", "’"].contains($0) }.trimmed()
        slot.text = exact
        slot.awaitingBody = false
        draft = slot
        unresolvedSteps.removeAll { $0.asciiLowercased().containsText("waiting for") }
        unresolvedSteps.append("Draft ready (\(slot.kind.debugName)): \"\(exact)\"")
        return true
    }

    /// Binds a verified active window & conversation/channel identity (e.g. WhatsApp chat "Ahmed").
    public mutating func bindTarget(hwnd: Int, processName: String, windowTitle: String, entityIdentity: String) {
        boundTarget = TargetBinding(
            windowHwnd: hwnd, processName: processName, windowTitle: windowTitle, entityIdentity: entityIdentity,
            valid: true)
        if draft?.targetIdentity.isEmpty == true { draft?.targetIdentity = entityIdentity }
    }

    /// Sets or updates a draft message/comment explicitly (always draft-only until authorized!).
    public mutating func setDraft(_ kind: DraftKind, text: String, composerId: String?) {
        draft = DraftSlot(
            kind: kind, text: text, targetIdentity: boundTarget?.entityIdentity ?? "", composerId: composerId)
    }

    /// Holds outgoing send/post actions (e.g. `"Wait, pause it"` / `"Don't send it yet"`).
    public mutating func holdOutgoingDraft() {
        draft?.authorizedToSend = false
        draft?.heldByUser = true
    }

    /// Invalidates the bound target immediately if the user switched chats/windows!
    public mutating func observeLiveTarget(currentHwnd: Int, currentEntity: String?) {
        guard let target = boundTarget, !target.matchesLive(currentHwnd: currentHwnd, currentEntity: currentEntity)
        else { return }
        boundTarget?.valid = false
        draft?.authorizedToSend = false
    }

    /// Verifies standalone `"Send."` authorization against the live chat/target identity and draft.
    /// NEVER allows sending in a different chat or after a target switch!
    public mutating func authorizeStandaloneSend(currentHwnd: Int, currentEntity: String?) -> SendAuthVerdict {
        guard let draft, let text = draft.text else { return .noDraftBound }
        if draft.heldByUser { return .heldByUser }
        guard let target = boundTarget else { return .missingTargetBinding }
        if !target.valid {
            return .targetInvalidated(expected: target.entityIdentity, actual: currentEntity ?? "<changed>")
        }
        if !target.matchesLive(currentHwnd: currentHwnd, currentEntity: currentEntity) {
            boundTarget?.valid = false
            self.draft?.authorizedToSend = false
            return .targetInvalidated(expected: target.entityIdentity, actual: currentEntity ?? "<unknown>")
        }
        self.draft?.authorizedToSend = true
        return .authorized(draftText: text, targetIdentity: target.entityIdentity)
    }

    /// Clears recipient bindings & send permissions whenever a new unrelated task starts!
    public mutating func resetForUnrelatedTask(_ next: SteerEvent) { self = .fromUtterance(next) }

    public mutating func recordEffect(step: Int, tool: String, summary: String, state: VerificationState) {
        completedEffects.append(CommittedEffect(step: step, tool: tool, summary: summary, verification: state))
        completedEffects.removeFirst(max(completedEffects.count - 24, 0))
    }

    public mutating func recordCanvasDrag(_ kind: String, x0: Int, y0: Int, x1: Int, y1: Int) {
        let shape = CanvasShapeRecord(
            kind: kind, left: min(x0, x1), top: min(y0, y1), right: max(x0, x1), bottom: max(y0, y1))
        if shape.right - shape.left < 12 && shape.bottom - shape.top < 12 { return }
        canvasShapes.append(shape)
        canvasShapes.removeFirst(max(canvasShapes.count - 10, 0))
    }

    /// Labels the topmost shape near the click, or else the newest shape without a label.
    public mutating func attachCanvasLabel(clickXY: (x: Int, y: Int)?, text: String) {
        let clean = text.trimmed()
        if clean.isEmpty { return }
        let clicked = clickXY.flatMap { p in
            canvasShapes.lastIndex {
                p.x >= $0.left - 30 && p.x <= $0.right + 30 && p.y >= $0.top - 30 && p.y <= $0.bottom + 30
            }
        }
        if let i = clicked ?? canvasShapes.lastIndex(where: { $0.label == nil }) {
            canvasShapes[i].label = clean.scalarPrefix(36)
        }
    }

    public mutating func clearCanvasShapes() { canvasShapes.removeAll() }

    public mutating func recordVerification(_ state: VerificationState, evidence: String) {
        verificationState = state
        if evidence.trimmed().isEmpty { return }
        verificationEvidence.append(evidence)
        if verificationEvidence.count > 8 { verificationEvidence.removeFirst() }
    }

    /// Direct answer for `"What's left?"` (EVA2.md §The experience).
    public func statusReport() -> String {
        var parts: [String] = []
        if let t = boundTarget, !t.entityIdentity.isEmpty {
            parts.append("Target: \(t.entityIdentity) (\(t.valid ? "bound" : "invalidated"))")
        }
        if !completedEffects.isEmpty {
            parts.append("Completed: \(completedEffects.suffix(3).map(\.summary).joined(separator: "; "))")
        }
        if let evidence = verificationEvidence.last {
            parts.append("Verified (\(verificationState.label)): \(evidence)")
        }
        if let d = draft {
            if let text = d.text {
                parts.append("Pending \(d.kind.debugName) draft (unsent\(d.heldByUser ? ", held" : "")): \"\(text)\"")
            } else {
                parts.append("Pending \(d.kind.debugName) draft: awaiting your words")
            }
        }
        if !dependencies.isEmpty { parts.append("Queued next: \(dependencies.joined(separator: " -> "))") }
        if !constraints.isEmpty { parts.append("Constraints: \(constraints.joined(separator: "; "))") }
        return parts.isEmpty ? "Active goal: \(goal) (no pending drafts)." : parts.joined(separator: " | ")
    }

    /// Compact structured block preserved verbatim across context compaction & provider handoffs.
    public func toPromptBlock() -> String {
        var out = ""
        if !constraints.isEmpty {
            out += "[TASK CONSTRAINTS — MUST PRESERVE]: \(constraints.joined(separator: " | "))\n"
        }
        if let t = boundTarget {
            out += "[BOUND TARGET]: \(t.entityIdentity) (window=\"\(t.windowTitle)\", valid=\(t.valid))\n"
        }
        if let d = draft {
            if let body = d.text {
                out += "[ACTIVE DRAFT (\(d.kind.debugName), authorized_to_send=\(d.authorizedToSend), held=\(d.heldByUser))]: \"\(body)\"\n"
            } else {
                out += "[PENDING EMPTY DRAFT (\(d.kind.debugName))]: Wait for the user's dictated text.\n"
            }
        }
        if !dependencies.isEmpty { out += "[QUEUED DEPENDENCIES]: \(dependencies.joined(separator: " -> "))\n" }
        if !canvasShapes.isEmpty {
            out += "[RECENT CANVAS SHAPES (exact screen coords; use edge midpoints for connectors & select top shape to send behind)]:\n"
            for (i, s) in canvasShapes.enumerated() {
                let label = s.label.map { " \"\($0)\"" } ?? ""
                let (c, l, r) = (s.center, s.leftMid, s.rightMid)
                out += "- #\(i + 1) \(s.kind)\(label) [\(s.left),\(s.top)..\(s.right),\(s.bottom)] "
                    + "center=(\(c.x),\(c.y)) L=(\(l.x),\(l.y)) R=(\(r.x),\(r.y))\n"
            }
        }
        return out
    }

    private mutating func extractConstraints(_ text: String) {
        let low = text.asciiLowercased()
        func mentions(_ phrases: String...) -> Bool { phrases.contains { low.containsText($0) } }
        func add(_ constraint: String) {
            if !constraints.contains(constraint) { constraints.append(constraint) }
        }
        if mentions("most popular", "top video") {
            add("Select Videos -> Popular (never substitute latest upload)")
        }
        let hold = mentions("don't send", "dont send", "do not send", "draft only")
        if hold { add("Draft only — do not send or post yet") }
        if mentions("in the browser", "in browser") { add("Use web browser tab (not desktop app)") }
        if mentions("incognito", "private window") { add("Use Incognito/Private browser window") }
        if hold { holdOutgoingDraft() }
    }

    private mutating func detectDraftIntent(_ text: String) {
        let trimmed = text.trimmed().trimmingScalarsEnd { [".", "!", "?", ","].contains($0) }
        let low = trimmed.asciiLowercased()
        let identity = boundTarget?.entityIdentity ?? ""

        // Detect unfinished open draft slot: "and comment" / "comment" / "reply" followed by pause
        if ["comment", "and comment", "leave a comment", "and leave a comment"].contains(low)
            || low.endsWith(" and comment") || low.endsWith(" leave a comment") {
            if draft == nil {
                draft = DraftSlot(kind: .comment, text: nil, targetIdentity: identity, awaitingBody: true)
                unresolvedSteps.append("Waiting for comment text")
            }
            return
        }

        // Detect explicit quoted draft: `Type 'Who is this?' in this WhatsApp chat`
        if let quoted = extractQuotedLiteral(trimmed) {
            let kind: DraftKind = low.containsText("comment") ? .comment : low.containsText("mail") ? .email : .message
            draft = DraftSlot(kind: kind, text: quoted, targetIdentity: identity)
        }
    }
}

/// Five separated application-level context views (EVA2.md §Voice & Memory / Skydive-Neo).
/// Keeps static instructions, current screen, session history + pending task constraints,
/// live speech, and execution results cleanly isolated so compaction never drops pending work.
public struct SessionStateViews: Equatable, Sendable {
    public var staticInstructions: String
    public var currentScreen: String
    public var sessionHistory: String
    public var liveSpeech: String
    public var executionResults: String

    public init(
        staticInstructions: String = "", currentScreen: String = "", sessionHistory: String = "",
        liveSpeech: String = "", executionResults: String = ""
    ) {
        self.staticInstructions = staticInstructions
        self.currentScreen = currentScreen
        self.sessionHistory = sessionHistory
        self.liveSpeech = liveSpeech
        self.executionResults = executionResults
    }

    public func renderTurnPrompt(task: TaskRecord?) -> String {
        func section(_ text: String) -> String {
            let text = text.trimmed()
            return text.isEmpty ? "" : text + "\n"
        }
        return section(liveSpeech) + (task?.toPromptBlock() ?? "") + section(executionResults)
            + section(sessionHistory) + section(currentScreen)
    }
}

private func stripDependencyLead(_ s: String) -> String {
    let low = s.asciiLowercased()
    for lead in ["and then ", "after that, ", "after that ", "then "] where low.startsWith(lead) {
        return s[s.utf8.index(s.startIndex, offsetBy: lead.utf8.count)...].trimmed()
    }
    return s.trimmed()
}

private func extractQuotedLiteral(_ s: Substring) -> String? {
    for (open, close) in [("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’")] {
        if let inner = s.splitOnce(open)?.1.splitOnce(close)?.0.trimmed(), !inner.isEmpty { return inner }
    }
    return nil
}
