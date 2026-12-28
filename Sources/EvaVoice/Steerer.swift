import EvaCore
import Foundation

private let sessionCounter = NSLock()
nonisolated(unsafe) private var nextSessionId: UInt64 = 1

/// A process-wide unique id for mic sessions, utterances and text-box sessions.
public func nextSession() -> UInt64 {
    sessionCounter.withLock {
        defer { nextSessionId += 1 }
        return nextSessionId
    }
}

public enum SteerDecision: Equatable, Sendable {
    case none
    /// Filler speech detected ("Uh, can you...") -> prepare readiness & screen concurrently with 0 LLM turns.
    case prepareSession(raw: String)
    /// User said "Wait" / "Hold on" / "Actually..." -> pause pending actions while resolving intent.
    case hold(raw: String)
    /// Immediate local cancellation ("Stop" / "Cancel" / "Abort").
    case stop(raw: String)
    /// Fired every `stride` (~3) new words while speaking/typing, or earlier on stable 2-word commands.
    case emitPartial(full: String, delta: String, wordCount: Int, isInitial: Bool)
    /// Fired on VAD silence or Enter
    case finalize(full: String, delta: String?, wordCount: Int, isInitial: Bool)
}

/// Incremental ~3-word mid-flight steerer shared by BOTH local streaming voice and live notch text input.
///
/// - User speaks `"open youtube and"` (3 words) -> immediately emits a partial so the agent starts
///   opening YouTube while the user is still talking.
/// - User continues `"... go to mrbeast"` (6 words) -> emits with `delta = "go to mrbeast"`,
///   `full = "open youtube and go to mrbeast"`.
/// - On VAD silence / Enter -> `finalize` with the complete utterance.
public struct IncrementalWordSteerer: Sendable {
    private let stride: Int
    private var lastSteeredWords: [String] = []
    public private(set) var hasStarted = false
    public private(set) var revision: UInt64 = 0
    private var preparedEmitted = false

    public init(stride: Int) {
        self.stride = max(stride, 1)
    }

    public mutating func reset() {
        lastSteeredWords.removeAll()
        hasStarted = false
        revision = 0
        preparedEmitted = false
    }

    /// Adaptive Eva 2 steering policy (EVA2.md §Voice):
    /// - "Stop" -> immediate Stop without waiting for word count
    /// - "Wait" / "Actually..." -> Hold pending action
    /// - "Uh, can you..." -> PrepareSession once per utterance (0 planning turns!)
    /// - Complete 2-word local commands ("Open Calculator ", "Scroll down.") -> dispatch early!
    /// - Ordinary speech -> stride (~3 words) with clean revision numbering.
    public mutating func onPartialAdaptive(_ rawText: String, requireWordBoundary: Bool) -> (SteerDecision, SteerSignal) {
        let trimmed = rawText.trimmed()
        if trimmed.isEmpty { return (.none, .speech) }
        let signal = classifySpeechSignal(trimmed)
        switch signal {
        case .stop:
            revision += 1
            return (.stop(raw: trimmed), .stop)
        case .hold:
            revision += 1
            return (.hold(raw: trimmed), .hold)
        case .prepareSession:
            if !preparedEmitted && !hasStarted {
                preparedEmitted = true
                return (.prepareSession(raw: trimmed), .prepareSession)
            }
            return (.none, .prepareSession)
        case .directLocal where !hasStarted:
            if endsAtWordBoundary(rawText) {
                let words = trimmed.splitWhitespace()
                if words.count >= 2 && words.count < stride {
                    lastSteeredWords = words
                    hasStarted = true
                    revision += 1
                    let full = words.joined(separator: " ")
                    return (.emitPartial(full: full, delta: full, wordCount: words.count, isInitial: true), .directLocal)
                }
            }
        default:
            break
        }

        let decision = onPartial(rawText, requireWordBoundary: requireWordBoundary)
        if case .emitPartial = decision { revision += 1 }
        return (decision, signal)
    }

    /// Feed a live streaming partial transcript or live text-box buffer.
    public mutating func onPartial(_ rawText: String, requireWordBoundary: Bool) -> SteerDecision {
        let trimmed = rawText.trimmed()
        if trimmed.isEmpty { return .none }
        // "Don't do the ..." or "Okay okay scratch this ..." can refer to a paused task.
        // Strip leading conversational filler before checking control phrases so a partial
        // never spawns a zombie discard fragment onto the task stack.
        var lower = trimmed.asciiLowercased().replacingText("’", with: "'")
        lower = Russian.interpret(lower) ?? lower
        var command = lower[...]
        while true {
            let before = command.utf8.count
            for filler in ["please ", "okay ", "ok ", "alright ", "uh ", "um ", "so ", "no ", "bro "] {
                if let rest = command.strippingPrefix(filler) {
                    command = rest.trimmingScalarsStart { $0 == " " || $0 == "," }
                }
            }
            if command.utf8.count == before { break }
        }
        let discards = [
            "scratch ", "cancel ", "forget ", "drop ", "skip ", "don't ", "do not ", "never mind", "nevermind", "stop ",
        ]
        if discards.contains(where: { command.startsWith($0) }) { return .none }
        let allWords = trimmed.splitWhitespace()

        // Exclude the trailing potentially-incomplete token when typing without trailing space
        // OR when streaming subword ASR partials (e.g. "Open Google Do" -> wait until "Docs" completes!).
        var complete = allWords[...]
        if !endsAtWordBoundary(rawText) {
            if allWords.count <= 1 { return .none }
            complete = allWords.dropLast()
        }

        let prevLen = lastSteeredWords.count
        if complete.count < prevLen + stride { return .none }

        // Nemotron often releases 2–5 words at once. Keep the stride anchored
        // to the utterance, even when one decoder update crosses two boundaries.
        if !requireWordBoundary {
            let strided = complete.prefix(prevLen + stride)
            if !hasStarted && !hasActionableStarter(Array(strided)) {
                // Skip pure conversational filler ("Uh, can you") AND bare objectless verbs
                // ("Can you open", "Can you draw") so Turn 1 always fires with the first real target!
                if !hasActionableStarter(Array(complete)) { return .none }
            } else {
                complete = strided
            }
        }
        let words = Array(complete)
        let delta = words[prevLen...].joined(separator: " ")
        let full = words.joined(separator: " ")
        let isInitial = !hasStarted

        lastSteeredWords = words
        hasStarted = true

        return .emitPartial(full: full, delta: delta, wordCount: words.count, isInitial: isInitial)
    }

    /// Finalize the utterance on VAD end-of-speech or Enter press.
    public mutating func onFinal(_ rawText: String) -> SteerDecision {
        let trimmed = rawText.trimmed()
        if trimmed.isEmpty {
            reset()
            return .none
        }
        let words = trimmed.splitWhitespace()
        let prevLen = lastSteeredWords.count
        // A confirmed partial is already in flight (or may even be complete).
        // Only ASR adds punctuation. Preserve case and symbols in typed commands.
        if words == lastSteeredWords {
            reset()
            return .none
        }
        let delta = words.count > prevLen
            ? words[prevLen...].joined(separator: " ")
            : words.joined(separator: " ")
        let isInitial = !hasStarted
        reset()
        return .finalize(full: words.joined(separator: " "), delta: delta, wordCount: words.count, isInitial: isInitial)
    }
}

private func endsAtWordBoundary(_ text: String) -> Bool {
    guard let last = text.unicodeScalars.last else { return false }
    return last.properties.isWhitespace || ".!?,".unicodeScalars.contains(last)
}

private func cleanedWord(_ word: String) -> String {
    String(String.UnicodeScalarView(word.unicodeScalars.filter { $0.isAlphanumeric })).asciiLowercased()
}

/// Initial partial starter check: in addition to skipping filler words, also waits 1 more word
/// if the ONLY non-filler token so far is a bare transitive verb with no target yet
/// (e.g. `"Can you open"` -> waits ~250ms for `"Can you open Paint"`!).
private func hasActionableStarter(_ words: [String]) -> Bool {
    let meaningful = words.map(cleanedWord).filter { !$0.isEmpty && !isFillerWord($0) }
    if meaningful.isEmpty { return false }
    if meaningful.count == 1 && Russian.isBareVerb(meaningful[0]) { return false }
    if meaningful.count == 1 && bareStarters.contains(meaningful[0]) { return false }
    return true
}

private let bareStarters: Set<String> = [
    "open", "launch", "start", "close", "draw", "build", "built", "create", "add", "click", "press", "type",
    "write", "search", "find", "play", "watch", "highlight", "annotate", "scroll", "drag", "drop", "copy",
    "paste", "send", "text", "message", "see", "cant", "dont", "first", "sure", "going", "good", "enough",
    "easier", "bro", "app", "then", "which",
]

public func hasActionableText(_ raw: String) -> Bool {
    hasActionableContent(raw.splitWhitespace())
}

/// Classifies an utterance or partial transcript into its Eva 2 steering signal.
public func classifySpeechSignal(_ raw: String) -> SteerSignal {
    var clean = String(raw.trimmed().trimmingScalarsEnd { ".!?,".unicodeScalars.contains($0) })
        .asciiLowercased()
        .replacingText("’", with: "'")
    clean = Russian.interpret(clean) ?? clean
    let text = (clean.strippingPrefix("please ") ?? clean[...]).trimmed()

    if ["stop", "cancel", "abort", "stop now", "stop everything", "cancel all"].contains(text) {
        return .stop
    }

    if ["wait", "hold on", "wait a second", "hold up", "actually"].contains(text)
        || ["wait,", "wait ", "hold on", "actually,", "actually ", "no, wait", "no wait"]
            .contains(where: { text.startsWith($0) })
    {
        return .hold
    }

    func startsOrContains(_ p: String) -> Bool { text.startsWith(p) || text.containsText(" \(p)") }

    if ["while that loads", "while it loads", "while that's loading", "while that is loading", "in the meantime"]
        .contains(where: startsOrContains)
    {
        return .parallelPrep
    }

    if ["and then ", "after that ", "after that, ", "then after that "].contains(where: startsOrContains) {
        return .appendDependency
    }

    if !hasActionableStarter(text.splitWhitespace()) { return .prepareSession }

    if isCompleteTwoWordLocal(text) && !Russian.mayContinue(raw) { return .directLocal }

    return .speech
}

private func isCompleteTwoWordLocal(_ text: String) -> Bool {
    let parts = text.splitWhitespace()
    guard parts.count == 2 else { return false }
    let (v, target) = (parts[0], parts[1])
    if ["open", "launch", "start"].contains(v) {
        return [
            "calculator", "calc", "notepad", "youtube", "docs", "gmail", "whatsapp", "github", "spotify",
            "discord", "paint", "blender", "excalidraw", "figma", "settings", "terminal", "explorer",
            "downloads", "desktop", "documents", "dia",
        ].contains(target)
    }
    if v == "scroll" && ["up", "down", "left", "right"].contains(target) { return true }
    switch (v, target) {
    case ("pause", "it"), ("pause", "video"), ("play", "it"): return true
    default: return false
    }
}

func hasActionableContent(_ words: [String]) -> Bool {
    words.contains { word in
        let clean = cleanedWord(word)
        return !clean.isEmpty && !isFillerWord(clean)
    }
}

private func isFillerWord(_ clean: String) -> Bool {
    Russian.isFiller(clean) || englishFillers.contains(clean)
}

private let englishFillers: Set<String> = [
    "uh", "um", "erm", "ah", "oh", "hmm", "hm", "like", "can", "could", "would", "you", "please", "hey", "and",
    "so", "well", "know", "i", "youre", "were", "just", "want", "to", "what", "whats", "how", "okay", "ok",
    "actually", "the", "a", "an", "on", "in", "at", "of", "as", "is", "it", "have", "my", "this", "that",
    "thats", "also", "here", "there", "theres", "but", "if", "or", "for", "with", "nah", "mean", "meant",
    "didnt", "without", "put", "go", "get", "make", "take", "one", "no", "now", "let", "me", "us", "we", "do",
    "does", "did", "some", "then", "its", "im", "cool", "nice", "great", "alright", "all", "right", "yeah",
    "yes", "yep", "yup", "bro", "man", "yo", "wait",
]

/// EVA3 §3.4: Grammar-guarded dormant wake-word classifier (inspired by Benson).
/// Distinguishes direct address (`"Eva, open YouTube"`, `"Hey Eva pause"`) from
/// third-person side-talk (`"the Eva repo"`, `"this is Eva"`, `"about Eva"`).
public enum DormantWakeDecision: Equatable, Sendable {
    /// Side talk or no wake word — remain dormant.
    case none
    /// Clear direct address with command payload ready to dispatch.
    case direct(command: String)
    /// Bare wake word alone (`"Eva"`, `"Hey Eva"`) — prompt/listen briefly without acting.
    case ambiguousBare
}

public func classifyDormantWake(_ transcript: String, wakeWord: String) -> DormantWakeDecision {
    let wake = wakeWord.trimmed().asciiLowercased()
    if wake.isEmpty { return .none }
    let clean = transcript.trimmed().replacingText("’", with: "'")
    if clean.isEmpty { return .none }
    let tokens = clean.asciiLowercased().splitWhitespace()
    if tokens.isEmpty { return .none }

    func trimming(_ s: String, _ set: String) -> Substring {
        s.trimmingScalars { set.unicodeScalars.contains($0) }
    }

    // Strip optional polite vocative greeting ONLY at the very start of the utterance
    let startIndex = ["hey", "ok", "okay", "yo", "hi", "hello"].contains(String(trimming(tokens[0], ",.!?"))) ? 1 : 0
    guard startIndex < tokens.count else { return .none }
    let candidate = tokens[startIndex]
    if String(trimming(candidate, ",.!?:;\"'")) != wake {
        // Wake word mentioned mid-sentence (e.g. "open the Eva repo", "this is Eva") -> side talk!
        return .none
    }

    // Bare wake word ("Eva", "Hey Eva.") -> AmbiguousBare
    if startIndex + 1 >= tokens.count { return .ambiguousBare }

    // Reject possessive or noun-compound side talk right after the wake word ("Eva's repo", "Eva repo is...")
    let next = String(trimming(tokens[startIndex + 1], ",.!?"))
    if candidate.endsWith("'s")
        || ["is", "was", "has", "repo", "project", "app", "branch", "code", "version", "build"].contains(next)
    {
        return .none
    }

    // Extract original-casing command payload after the wake token
    let command = clean.splitWhitespace()[(startIndex + 1)...]
        .joined(separator: " ")
        .trimmingScalarsStart { ",:- ".unicodeScalars.contains($0) }
        .trimmed()
    return command.isEmpty ? .ambiguousBare : .direct(command: command)
}
