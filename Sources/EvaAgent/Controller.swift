// Deterministic decision controller and finite-choice candidate ranker (EVA2.md §2).
//
// Evaluates finite candidate sets WITH an explicit "None of these" option before spending a cloud LLM turn or
// clicking the wrong control. Confidence NEVER grants authorization for consequential actions (Send, Post,
// Buy, Delete).

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

public struct ScoredCandidate: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var role: String
    public var score: Float
    public var probability: Float
    public var isNoneOfThese: Bool

    enum CodingKeys: String, CodingKey {
        case id, label, role, score, probability
        case isNoneOfThese = "is_none_of_these"
    }
}

public enum EvidenceNeed: Equatable, Sendable {
    /// Run a fast targeted role/name query before spending a screenshot or LLM turn.
    case targetedUia(roles: [String], nameHint: String?, reason: String)
    /// Inspect the parent/children of ambiguous controls or take a tight crop.
    case inspectAmbiguous(candidateIds: [String], reason: String)
    /// Capture a cropped screenshot because the accessibility tree lacks sufficient structure.
    case selectiveScreenshot(reason: String)
}

public enum ControllerDecision: Equatable, Sendable {
    /// Immediate local cancellation.
    case stop
    /// Filler speech only: prepare the session without spending a planning turn.
    case waitForSpeech(reason: String)
    /// Hold pending actions while resolving a pause or correction ("Wait", "Actually...").
    case hold(reason: String)
    /// Answer a status query ("What's left?") directly from the TaskRecord without mutating the desktop.
    case answerStatus
    /// High-confidence, eligible, reversible local action (ready to run once readiness is verified).
    case executeLocal(
        tool: String, args: JSONValue, hasTrailingClause: Bool, confidence: Float, candidates: [ScoredCandidate])
    /// Consequential action (Send / Post / Delete / Purchase): MUST pass the authorization and target-binding gate.
    case requireAuthorization(verb: String, targetHint: String?, reason: String)
    /// "None of these" won or candidates were ambiguous: gather cheaper targeted evidence first.
    case gatherEvidence(need: EvidenceNeed, candidates: [ScoredCandidate])
    /// Defer complex planning, recovery, or multi-step reasoning to the user's selected provider.
    case consultPlanner(reason: String, candidates: [ScoredCandidate])
}

public enum CandidateIntent: Equatable, Sendable {
    case typeMessage, search, click, toggle
}

public enum Controller {
    private static let statusQueries: Set<String> = [
        "what's left", "whats left", "what is left", "what's pending", "whats pending", "what is pending", "status",
        "what did you do",
    ]
    private static let consequentialUtterances: Set<String> = [
        "send", "send it", "send message", "send the message", "post", "post it", "post comment", "post the comment",
        "submit order", "place order", "buy it", "buy now", "delete it", "delete forever", "delete permanently",
    ]

    /// Evaluates the current utterance and live snapshot deterministically in <0.2ms.
    public static func decide(_ input: SteerEvent, _ snap: UiSnapshot?, _ apps: AppCatalog?) -> ControllerDecision {
        switch input.signal {
        case .stop: return .stop
        case .hold: return .hold(reason: "User requested a pause or mid-flight correction.")
        case .prepareSession:
            return .waitForSpeech(reason: "Filler speech only; preparing session without spending a planning turn.")
        default: break
        }

        let trimmed = input.text.trimmed()
        if trimmed.isEmpty { return .waitForSpeech(reason: "Empty utterance.") }
        let clean = trimmed.trimmingScalarsEnd { [".", "!", "?", ","].contains($0) }
            .asciiLowercased().replacingText("’", with: "'")
        let cmd = stripConversationalPrefix(clean)

        // 1. Direct status introspection ("What's left?", "What is pending?")
        if statusQueries.contains(cmd) { return .answerStatus }

        // 2. Standalone consequential commit commands ("Send", "Post it", "Buy now", "Delete it").
        //    Confidence NEVER authorizes these: route explicitly to the authorization gate!
        if consequentialUtterances.contains(cmd) {
            return .requireAuthorization(
                verb: cmd, targetHint: nil,
                reason: "Consequential action requires bound target, unchanged draft, and explicit authorization.")
        }

        // 3. Unambiguous deterministic launches, location callouts, and playback toggles
        if let launch = Local.earlyLaunch(input, apps), !isConsequentialStep(launch.tool, launch.args) {
            return .executeLocal(
                tool: launch.tool, args: launch.args, hasTrailingClause: launch.hasTrailingClause, confidence: 0.96,
                candidates: [])
        }
        guard let snap else { return .consultPlanner(reason: "No UIA snapshot available yet.", candidates: []) }
        if let loc = Local.pointOut(input.text, snap) {
            return .executeLocal(
                tool: loc.tool, args: loc.args, hasTrailingClause: loc.hasTrailingClause, confidence: 0.93,
                candidates: [])
        }
        if let (tool, args) = Local.playback(input.text, snap) {
            return .executeLocal(tool: tool, args: args, hasTrailingClause: false, confidence: 0.95, candidates: [])
        }

        // 4. Finite-choice candidate ranking WITH an explicit "None of these"!
        if input.isFinal {
            // 4a. Direct message/text typing ("type <payload>" / "write <payload>")
            if let payload = directTypePayload(trimmed) {
                return interpretType(snap, payload, rankCandidates(snap, .typeMessage, payload))
            }
            // 4b. Direct click ("click <target>" / "press <target>" / "tap <target>")
            if let target = directClickTarget(cmd) {
                return interpretClick(target, rankCandidates(snap, .click, target))
            }
            // 4c. Direct toggle ("toggle <target>" / "check <target>" / "uncheck <target>")
            if let target = directToggleTarget(cmd) {
                return interpretToggle(target, rankCandidates(snap, .toggle, target))
            }
        }
        return .consultPlanner(reason: "Complex or multi-step request routed to selected model.", candidates: [])
    }

    /// Ranks visible, enabled controls for `intent` and `query` and appends an explicit calibrated
    /// "None of these" option.
    public static func rankCandidates(_ snap: UiSnapshot, _ intent: CandidateIntent, _ query: String) -> [ScoredCandidate] {
        let q = query.trimmed().asciiLowercased()
        var scored: [ScoredCandidate] = snap.nodes.compactMap { node in
            // Filter out disabled and empty-rect controls strictly!
            guard node.isEnabled, !node.rect.isEmpty else { return nil }
            let score = score(node, intent, q, snap.window.rect)
            guard score > 0 else { return nil }
            let label = [node.name, node.automationId].first { !$0.isEmpty } ?? node.role
            return ScoredCandidate(
                id: node.id, label: label, role: node.role, score: score, probability: 0, isNoneOfThese: false)
        }
        // A calibrated baseline, so poor/wrong-region matches (like browser address bars when typing a WhatsApp
        // message!) lose to "None of these"!
        let baseline: Float = switch intent {
        case .typeMessage: 4.6
        case .search: 4.2
        case .click, .toggle: 4.8
        }
        scored.append(ScoredCandidate(
            id: "none", label: "None of these", role: "none", score: baseline, probability: 0, isNoneOfThese: true))

        // Keep the top 5 candidates and "None of these". Swift's sort is stable.
        var kept: [ScoredCandidate] = []
        for item in scored.sorted(by: { $0.score > $1.score }) where item.isNoneOfThese || kept.count < 5 {
            kept.append(item)
        }

        // Softmax probability normalization
        let best = kept.map(\.score).max() ?? 0
        let weights = kept.map { expf(($0.score - best) * 1.15) }
        let sum = max(weights.reduce(0, +), 1e-6)
        for i in kept.indices { kept[i].probability = weights[i] / sum }
        return kept.sorted { $0.probability > $1.probability }
    }

    private static let composerWords = [
        "type a message", "message", "comment", "reply", "compose", "write a", "chat", "editor", "document",
    ]

    private static func score(_ node: UiNode, _ intent: CandidateIntent, _ q: String, _ win: Rect) -> Float {
        let name = node.name.trimmed().asciiLowercased()
        let aid = node.automationId.trimmed().asciiLowercased()
        let relY = Float(node.center.y - win.top) / Float(max(win.height, 1))
        let relX = Float(node.center.x - win.left) / Float(max(win.width, 1))
        let isField = node.role == "edit" || node.role == "combo"
        func named(_ words: String...) -> Bool { words.contains { name.containsText($0) } }

        switch intent {
        case .typeMessage:
            guard isField else { return 0 }
            // Strongly reject browser address bars and chat-list search bars!
            if named("address", "search or ask anything", "search or enter", "url") { return 0.4 }
            if named("search", "filter") || aid.containsText("search") { return 1.2 }
            var score: Float = 4.2
            if composerWords.contains(where: { name.containsText($0) || aid.containsText($0) }) { score += 3.6 }
            if node.hasFocus { score += 2.2 }
            // Message composers typically sit in the lower half / main content pane
            if relY >= 0.55 { score += 1.2 }
            if relX >= 0.25 { score += 0.5 }
            return score
        case .search:
            guard isField else { return 0 }
            var score: Float = 2
            if named("search") || aid.containsText("search") { score += 4.5 }
            if relY <= 0.30 { score += 1 }
            if node.hasFocus { score += 1 }
            return score
        case .click:
            guard node.isInteractive, !["doc", "win", "pane"].contains(node.role), !q.isEmpty, !name.isEmpty else {
                return 0
            }
            var score: Float
            if name == q {
                score = 8.4
            } else if name.startsWith(q) && name.utf8.count <= q.utf8.count + 18 {
                score = 6.8
            } else if containsWordPhrase(name, q) {
                score = 5.6
            } else if q.utf8.count >= 4 && name.containsText(q) {
                score = 4.4
            } else {
                return 0
            }
            if ["btn", "tab", "link", "menu"].contains(node.role) { score += 0.8 }
            if node.hasFocus { score += 0.4 }
            return score
        case .toggle:
            guard ["chk", "rad", "btn"].contains(node.role), !q.isEmpty, !name.isEmpty else { return 0 }
            var score: Float
            if name == q {
                score = 8.2
            } else if containsWordPhrase(name, q) {
                score = 6.2
            } else if q.utf8.count >= 4 && name.containsText(q) {
                score = 4.8
            } else {
                return 0
            }
            if node.role == "chk" { score += 1 }
            return score
        }
    }

    /// The best candidate and how far it is ahead of the second.
    private static func lead(_ ranked: [ScoredCandidate]) -> Float {
        ranked[0].probability - (ranked.count > 1 ? ranked[1].probability : 0)
    }

    private static func ambiguous(_ ranked: [ScoredCandidate], _ reason: String) -> ControllerDecision {
        let ids = ranked.filter { !$0.isNoneOfThese }.prefix(2).map(\.id)
        return .gatherEvidence(need: .inspectAmbiguous(candidateIds: ids, reason: reason), candidates: ranked)
    }

    // `ranked` always holds "None of these", so it is never empty.

    private static func interpretType(_ snap: UiSnapshot, _ payload: String, _ ranked: [ScoredCandidate]) -> ControllerDecision {
        let best = ranked[0]
        if best.isNoneOfThese {
            // Missing message composer (the WhatsApp bug from EVA2.md)!
            // Run a fast targeted query instead of clicking the browser search!
            let percent = String(format: "%.0f", Double(best.probability * 100))
            return .gatherEvidence(
                need: .targetedUia(
                    roles: ["edit", "combo"], nameHint: "message",
                    reason: "No reliable composer in \(snap.window.title) snapshot (NoneOfThese=\(percent)%); running targeted UIA editor query."),
                candidates: ranked)
        }
        guard best.probability >= 0.72, lead(ranked) >= 0.25 else {
            return ambiguous(ranked, "Multiple plausible text fields; inspecting subtree before typing.")
        }
        // Draft only (`press_enter: false`): NEVER auto-send!
        return .executeLocal(
            tool: "type_text",
            args: ["id": .string(best.id), "name": .string(best.label), "text": .string(payload), "press_enter": false],
            hasTrailingClause: false, confidence: best.probability, candidates: ranked)
    }

    private static func interpretClick(_ target: String, _ ranked: [ScoredCandidate]) -> ControllerDecision {
        let best = ranked[0]
        if best.isNoneOfThese {
            return .gatherEvidence(
                need: .targetedUia(
                    roles: ["btn", "tab", "link", "menu"], nameHint: target,
                    reason: "Control '\(target)' not confidently matched in current UIA snapshot."),
                candidates: ranked)
        }
        let args: JSONValue = ["id": .string(best.id), "name": .string(best.label)]
        if isConsequentialStep("click", args) {
            return .requireAuthorization(
                verb: "click \(best.label)", targetHint: best.label,
                reason: "Confidence never authorizes consequential controls like Send, Post, Buy, or Delete.")
        }
        guard best.probability >= 0.78, lead(ranked) >= 0.28 else {
            return ambiguous(ranked, "Ambiguous click match for '\(target)'; inspecting context first.")
        }
        return .executeLocal(
            tool: "click", args: args, hasTrailingClause: false, confidence: best.probability, candidates: ranked)
    }

    private static func interpretToggle(_ target: String, _ ranked: [ScoredCandidate]) -> ControllerDecision {
        let best = ranked[0]
        if best.isNoneOfThese {
            return .consultPlanner(reason: "Toggle target '\(target)' not visible in UIA.", candidates: ranked)
        }
        guard best.probability >= 0.76, lead(ranked) >= 0.25 else {
            return .consultPlanner(reason: "Ambiguous toggle target '\(target)'.", candidates: ranked)
        }
        return .executeLocal(
            tool: "toggle", args: ["id": .string(best.id), "name": .string(best.label)], hasTrailingClause: false,
            confidence: best.probability, candidates: ranked)
    }

    // MARK: Parsing

    private static let conversationalPrefixes = [
        "uh, ", "uh ", "um, ", "um ", "okay, ", "okay ", "ok, ", "ok ", "please ", "can you ", "could you ", "just ",
        "now ",
    ]

    private static func stripConversationalPrefix(_ text: String) -> String {
        var s = text[...]
        while true {
            let before = s
            for prefix in conversationalPrefixes {
                if let rest = s.strippingPrefix(prefix) {
                    s = rest.trimmingScalarsStart { $0.properties.isWhitespace }
                }
            }
            if s == before { return s.trimmed() }
        }
    }

    private static func directTypePayload(_ raw: String) -> String? {
        let trimmed = raw.trimmed().trimmingScalarsEnd { $0 == "." || $0 == "!" }
        let low = trimmed.asciiLowercased()
        guard let prefix = ["type ", "write "].first(where: { low.startsWith($0) }) else { return nil }
        let tail = String(trimmed.utf8.dropFirst(prefix.utf8.count))!.trimmed()
        // Reject multi-clause typing commands ("type hello and send") so the planner/task record handles both
        let tailLow = tail.asciiLowercased()
        if tail.isEmpty || [" and ", " then ", " in ", " into "].contains(where: { tailLow.containsText($0) }) {
            return nil
        }
        let unquoted = tail.trimmingScalars { ["\"", "'", "“", "”", "‘", "’"].contains($0) }.trimmed()
        return unquoted.isEmpty ? nil : unquoted
    }

    private static func directTarget(_ cmd: String, _ verbs: [String]) -> String? {
        guard let rest = verbs.lazy.compactMap({ cmd.strippingPrefix($0) }).first?.trimmed(), !rest.isEmpty,
              !rest.containsText(" and "), !rest.containsText(" then ")
        else { return nil }
        var target = rest[...]
        while let after = target.strippingPrefix("the ") { target = after }
        return String(target)
    }

    private static func directClickTarget(_ cmd: String) -> String? {
        guard let target = directTarget(cmd, ["click ", "click on ", "press ", "tap "]) else { return nil }
        var clean = target[...]
        for suffix in [" button", " tab"] {
            while let before = clean.strippingSuffix(suffix) { clean = before }
        }
        let name = clean.trimmed()
        return name.isEmpty ? nil : name
    }

    private static func directToggleTarget(_ cmd: String) -> String? {
        guard let name = directTarget(cmd, ["toggle ", "check ", "uncheck "])?.trimmed(), !name.isEmpty else { return nil }
        return name
    }

    private static func containsWordPhrase(_ haystack: String, _ needle: String) -> Bool {
        func isWord(_ c: Unicode.Scalar?) -> Bool { c.map { $0.isAlphanumeric || $0 == "_" } ?? false }
        var before: Unicode.Scalar?
        var rest = haystack[...]
        // Matches do not overlap.
        while let (head, tail) = rest.splitOnce(needle) {
            if !isWord(head.unicodeScalars.last ?? before) && !isWord(tail.unicodeScalars.first) { return true }
            before = needle.unicodeScalars.last
            rest = tail
        }
        return false
    }
}
