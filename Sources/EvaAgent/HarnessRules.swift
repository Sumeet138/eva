// The decisions of the agent loop that need no desktop and no model.

import EvaCore
import EvaProviders

/// Bounds idle planning, including alternation between the same few actions.
/// A productive task can keep working across provider context rollovers.
struct Progress {
    private var goal = ""
    private var idle = 0
    private var recent: [PlannedStep] = []

    mutating func stalled(_ goal: String) -> Bool {
        if self.goal != goal { self = Progress(goal: goal) }
        idle += 1
        return idle > 3
    }

    mutating func observe(_ action: PlannedStep, changed: Bool) {
        let isPassive = ["wait", "watch_dom", "inspect", "screenshot", "snippet"].contains(action.tool)
        if changed || (!isPassive && !recent.contains(action)) { idle = 0 }
        if recent.count == 64 { recent.removeFirst() }
        recent.append(action)
    }

    init() {}

    private init(goal: String) { self.goal = goal }
}

/// The short user-facing plan in the response envelope, once it is complete.
func publicPlan(_ raw: String) -> String? {
    func skipSpace(_ s: Substring) -> Substring { s.trimmingScalarsStart { $0.properties.isWhitespace } }
    guard let body = skipSpace(raw[...]).strippingPrefix("{"),
          let field = skipSpace(body).strippingPrefix("\"thought\""),
          let value = skipSpace(field).strippingPrefix(":").map(skipSpace), value.utf8.first == UInt8(ascii: "\"")
    else { return nil }
    var isEscaped = false
    for (i, byte) in zip(value.utf8.indices, value.utf8).dropFirst() {
        if isEscaped {
            isEscaped = false
        } else if byte == UInt8(ascii: "\\") {
            isEscaped = true
        } else if byte == UInt8(ascii: "\"") {
            let literal = String(value[...i])
            guard let plan = (try? JSONValue(parsing: literal))?.stringValue?.trimmed(), !plan.isEmpty else { return nil }
            return plan.scalarPrefix(240)
        }
    }
    return nil
}

@Sendable func isReadyReply(_ raw: String) -> Bool {
    if raw.trimmed().equalsIgnoringASCIICase("READY") { return true }
    guard case .done(_, let summary)? = try? extractDecision(raw) else { return false }
    return summary.trimmed().equalsIgnoringASCIICase("READY")
}

func providerLimit(_ raw: String, _ provider: String) -> String? {
    let lower = raw.asciiLowercased()
    func mentions(_ phrases: String...) -> Bool { phrases.contains { lower.containsText($0) } }
    let label: String
    if mentions(
        "quota reached", "quota exceeded", "quota exhausted", "insufficient_quota", "usage limit reached",
        "hit your usage limit", "exceeded your current quota") {
        label = "quota reached"
    } else if mentions(
        "rate limit reached", "rate limit exceeded", "rate_limit_exceeded", "too many requests", "http 429") {
        label = "rate limited"
    } else {
        return nil
    }
    if let word = lower.splitOnce("resets in ")?.1.splitWhitespace().first {
        let delay = word.trimmingScalarsEnd { [".", ",", "\""].contains($0) }
        let digits = Array("0123456789".utf8), units = Array("smhd".utf8)
        if delay.utf8.count <= 24, let first = delay.utf8.first, digits.contains(first), let last = delay.utf8.last,
           units.contains(last), delay.utf8.allSatisfy({ digits.contains($0) || units.contains($0) }) {
            return "\(provider) \(label). Resets in \(delay). Switch providers or retry later."
        }
    }
    return "\(provider) \(label). Switch providers or retry later."
}

// MARK: - Judging "done"

func isPlaceholderDone(_ summary: String) -> Bool {
    let s = summary.trimmed()
    return s.unicodeScalars.count(where: \.isAlphanumeric) < 2
        || ["concise verified result", "<verified summary>"].contains(s.asciiLowercased())
}

func isDrawingRequest(_ goal: String) -> Bool {
    goal.unicodeScalars.split { !$0.isAlphanumeric }
        .contains { ["draw", "sketch", "illustrate", "drawing"].contains(String($0).asciiLowercased()) }
}

func isMissingDrawTool(_ summary: String) -> Bool {
    let s = summary.asciiLowercased().replacingText("’", with: "'")
    return ["can't draw", "cannot draw", "unable to draw", "no drawing tool", "can't access the canvas"]
        .contains { s.containsText($0) }
}

func isClarificationOrIncomplete(_ summary: String) -> Bool {
    let s = summary.trimmed(), low = s.asciiLowercased()
    return s.endsWith("?") || isMissingDrawTool(s) || low.startsWith("incomplete:")
        || [
            "is incomplete", "please specify", "haven't said what", "what would you like me to", "unable to verify",
            "cannot verify", "canvas is blank", "nothing was drawn",
        ].contains { low.containsText($0) }
}

func isMutatingDesktopTool(_ tool: String) -> Bool {
    ![
        "done", "inspect", "wait", "list_windows", "list_files", "list_apps", "read_file", "memory_read",
        "memory_search", "clipboard_read",
    ].contains(tool)
}

private let truthfulBlockers = [
    "could not", "couldn't", "cannot", "can't", "unable", "blocked", "not found", "not visible", "clarify",
    "permission", "sign in", "log in", "missing",
]
private let actionOptOuts = [
    "no desktop action", "no actions needed", "without clicking", "do not click", "don't click", "reply only",
    "just reply", "just answer", "just tell me", "what is on", "what's on", "what is open",
]
private let actionVerbs: Set<String> = [
    "scroll", "click", "press", "type", "write", "paste", "copy", "draw", "sketch", "fill", "toggle", "select", "drag",
    "snippet", "screenshot", "annotate", "highlight", "clear", "delete", "submit", "calculate", "multiply", "divide",
    "subtract",
]

/// Detects when a low-reasoning model claims `done` with 0 executed desktop actions
/// despite an explicit imperative desktop-action goal (e.g. "scroll down, click Issues",
/// "draw a house", "type hello and paste screenshot", "calculate 7*8 by clicking buttons").
func shouldRejectUnexecutedDone(_ goal: String, _ summary: String) -> Bool {
    let sum = summary.asciiLowercased(), low = goal.asciiLowercased()
    if isClarificationOrIncomplete(summary) || truthfulBlockers.contains(where: { sum.containsText($0) })
        || actionOptOuts.contains(where: { low.containsText($0) }) { return false }
    let words = low.unicodeScalars.split { !($0.isASCII && $0.isAlphanumeric) }.map { String($0) }
    return words.enumerated().contains { i, word in
        actionVerbs.contains(word)
            || (word == "paint"
                && !["open", "launch", "start", "close", "focus", "ms", "microsoft", "in"].contains(i > 0 ? words[i - 1] : ""))
    }
}

/// Detects when the model claims a requested document, link, file, or control is absent
/// from the screen so we can auto-verify once with a fast 360p SoM screenshot + 160-node DOM.
func shouldVisuallyVerifyMissingClaim(_ summary: String) -> Bool {
    let low = summary.asciiLowercased()
    return [
        "not on the screen", "not on screen", "not visible", "not found", "cannot find", "can't find", "couldn't find",
        "could not find", "cannot see", "can't see", "don't see", "do not see", "not present", "not shown",
        "not listed", "no documents", "no files", "no download", "isn't on screen", "aren't on screen",
        "are not on screen", "isn't visible", "aren't visible",
    ].contains { low.containsText($0) }
}

// MARK: - Other rules

func isContinuousUntilStopGoal(_ goal: String) -> Bool {
    let g = goal.asciiLowercased()
    return [
        "until i say stop", "until i stop", "until stopped", "until i tell you to stop", "hold a convo",
        "hold a conversation", "keep a convo", "keep a conversation", "keep chatting", "keep talking to",
        "keep texting", "keep replying", "keep playing", "keep diving", "endless mode", "forever until",
        "nonstop until", "don't stop until", "dont stop until", "keep going until", "monitor until",
    ].contains { g.containsText($0) }
}

func shouldConvertMidTurnWait(_ domChangedMidTurn: Bool, _ index: Int, _ planned: PlannedStep) -> Bool {
    domChangedMidTurn && index == 0 && planned.tool == "wait" && !hasSemanticDomWatch(planned.args)
}

func shouldRetryInitialTurn(_ diagnosis: FailureDiagnosis, attempts: Int, round: Int, dispatched: Int) -> Bool {
    diagnosis == .offline && attempts < 3 && round == 1 && dispatched == 0
}

// MARK: - Steering

func applyCumulativeVoiceUpdate(_ input: inout SteerEvent, _ committedPrefix: inout String, _ ev: SteerEvent) {
    let sameSession = ev.session != nil && ev.session == input.session
    let sameUtterance = sameSession && ev.utterance != nil && ev.utterance == input.utterance
    func merged(_ text: String) -> SteerEvent {
        var next = ev
        next.text = mergeVoiceClauses(committedPrefix, text)
        next.wordCount = next.text.splitWhitespace().count
        return next
    }
    if isExplicitCorrection(ev.text) || repeatsWithPlace(input.text, ev.text) && !sameUtterance {
        committedPrefix = ""
        input = ev
    } else if sameUtterance {
        let tail = Agenda.stripMidSentenceReversal(ev.text) ?? ""
        input = merged(tail.isEmpty ? ev.text : tail)
    } else if ev.extends(input) {
        committedPrefix = ""
        input = ev
    } else {
        // New refinement (possibly typed after speaking): freeze earlier clauses in `committedPrefix`
        // so subsequent partials of this new utterance NEVER overwrite clause #1!
        committedPrefix = input.text
        input = merged(ev.text)
    }
}

/// Whether the user says that Eva got the running request wrong: "no", "no no, search there", "not there",
/// "I meant the other one". Only what stands at the start counts.
func isExplicitCorrection(_ text: String) -> Bool {
    let low = text.trimmed().lowercased().replacingText("’", with: "'")
    var words = (Russian.interpret(low) ?? low).unicodeScalars
        .split { !$0.isAlphanumeric && $0 != "'" }.map { String($0) }[...]
    while let first = words.first, ["okay", "ok", "uh", "um", "oh", "well", "please", "sorry", "hey", "bro"].contains(first) {
        words = words.dropFirst()
    }
    let rest = words.joined(separator: " ")
    func begins(_ phrases: String...) -> Bool { phrases.contains { rest == $0 || rest.startsWith("\($0) ") } }
    if begins("no problem", "no worries", "no rush", "no need", "not only", "not bad", "not yet") { return false }
    if ["there", "in there", "over there", "that's wrong", "that is wrong", "wrong"].contains(rest) { return true }
    return begins(
        "no", "nope", "nah", "actually", "instead", "never mind", "nevermind", "scratch that", "forget that", "wait no",
        "not there", "not here", "not that", "not this", "not it", "not in", "not the", "not like", "i meant", "i mean",
        "i said", "wrong place", "wrong field", "wrong box", "wrong one", "wrong window", "wrong app", "wrong chat",
        "that's not", "thats not", "that is not", "that's the wrong", "thats the wrong", "it's the wrong",
        "wait not", "wait i meant", "wait i said")
}

/// "Search Swapnil there" while Eva works on "search Swapnil": the same request again, with the place it belongs.
func repeatsWithPlace(_ active: String, _ text: String) -> Bool {
    let place: Set<String> = ["there", "here"]
    let words = TypingIntent.words(text)
    guard let last = words.last, place.contains(last) else { return false }
    let known = Set(TypingIntent.words(active).filter { $0.utf8.count > 3 })
    return words.contains { known.contains($0) && !place.contains($0) }
}

func mergeVoiceClauses(_ existing: String, _ addition: String) -> String {
    let a = existing.trimmed(), b = addition.trimmed()
    if a.isEmpty { return b }
    if b.isEmpty { return a }
    let aLow = a.asciiLowercased(), bLow = b.asciiLowercased()
    if aLow.endsWith(bLow) { return a }
    if bLow.startsWith(aLow) { return b }
    if Agenda.unfinishedRequest(a) { return "\(a.trimmingScalarsEnd { [".", "!", "?", ","].contains($0) }) \(b)" }
    return [".", "!", "?"].contains { a.endsWith($0) } ? "\(a) \(b)" : "\(a). \(b)"
}
