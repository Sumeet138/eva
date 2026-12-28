import EvaCore
import Foundation

/// Single-line base system prompt that replaces Claude Code's heavy coding prompt.
func compactBasePrompt() -> String {
    "You are Eva, a fast \(Paths.os) desktop automation planner. Reply only with one raw JSON object. Never call built-in CLI tools."
}

/// Matches the harness, which starts a new session after this many turns.
private let maxClaudeHistoryTurns = 10

/// The reply is `nil` when the turn was cancelled or failed.
private struct PastTurn: Sendable {
    var request: String
    var reply: String?
}

private struct ClaudeTurnDone: Sendable {
    var isError: Bool
    var resultText: String
    var fallbackText: String
}

/// One `claude -p` process, which holds one conversation.
private final class LiveClaudeProcess: @unchecked Sendable {
    struct ActiveTurn: Sendable {
        var collector: TurnCollector
        var fallbackText = ""
        let done = Promise<ClaudeTurnDone>()
    }

    let model: String
    let effort: ReasoningEffort
    let child: ChildProcess
    let activeTurn: Locked<ActiveTurn?>
    // Only used by the turn that currently owns the process.
    var turnsSent = 0
    var lastSystemPrompt = ""

    init(exe: URL, env: [String: String]?, model: String, effort: ReasoningEffort) throws {
        self.model = model
        self.effort = effort
        let active = Locked<ActiveTurn?>(nil)
        activeTurn = active
        @Sendable func finish(_ result: (ActiveTurn) -> ClaudeTurnDone) {
            let turn = active.with { turn in
                defer { turn = nil }
                return turn
            }
            if let turn { turn.done.resolve(.success(result(turn))) }
        }
        do {
            child = try ChildProcess(
                exe: exe, args: buildClaudeStreamArgs(model, effort), env: env, cwd: scratchFolder("eva-claude-cwd"),
                onLine: { line, _ in
                    guard let event = StrictJSON.parse(line.trimmed()) else { return }
                    switch parseClaudeStreamLine(event) {
                    case .thinkingDelta(let text): active.with { $0 }?.collector.push(.thought(text))
                    case .textDelta(let text): active.with { $0 }?.collector.push(.text(text))
                    case .assistantFallback(let text):
                        if !text.isEmpty { active.with { $0?.fallbackText = text } }
                    case .result(let isError, let text):
                        finish { ClaudeTurnDone(isError: isError, resultText: text, fallbackText: $0.fallbackText) }
                    case .other: break
                    }
                },
                onEnd: {
                    finish {
                        ClaudeTurnDone(
                            isError: true, resultText: "Claude stream-json process exited before result",
                            fallbackText: $0.fallbackText)
                    }
                })
        } catch {
            throw withContext("failed to spawn \(exe.path) stream-json", error)
        }
    }

    func matches(_ model: String, _ effort: ReasoningEffort) -> Bool {
        self.model == model && self.effort == effort && child.isAlive
    }
}

/// Persistent warm bidirectional NDJSON client for Claude Code CLI
/// (`claude -p --input-format stream-json --output-format stream-json`).
/// Keeps process + auth + multi-turn KV-cached conversation alive across steps,
/// supports native base64 image blocks (vision!), streams thoughts/text live,
/// and pre-warms a standby process while idle for 0ms Turn-1 boot!
public final class WarmClaudeClient: Sendable {
    private struct State {
        var active: LiveClaudeProcess?
        var standby: LiveClaudeProcess?
        /// The conversation lives in the process, which is killed when a turn is cancelled.
        /// Its replacement gets these turns.
        var history: [PastTurn] = []
    }

    private let exe: URL
    private let account: UUID?
    private let useEnv: Bool
    private let state = Locked(State())

    public init(account: UUID?) throws {
        exe = try requireExecutable(.claude)
        self.account = account
        useEnv = true
    }

    /// Runs `testExe` with the environment of this process.
    init(testExe: URL) {
        exe = testExe
        account = nil
        useEnv = false
    }

    private func spawn(_ model: String, _ effort: ReasoningEffort) throws -> LiveClaudeProcess {
        let env = useEnv ? try accountEnv(.claude, id: account) : nil
        return try LiveClaudeProcess(exe: exe, env: env, model: model, effort: effort)
    }

    /// Pre-spawns a warm standby `claude -p --input-format stream-json` process while idle so
    /// the next command starts with 0ms process startup latency!
    public func prewarmSession(model: String, effort: ReasoningEffort) async throws {
        let model = model.trimmed()
        if state.with({ $0.standby })?.matches(model, effort) == true { return }
        let fresh = try spawn(model, effort)
        let old = state.with { s in
            defer { s.standby = fresh }
            return s.standby
        }
        await old?.child.shutdown()
    }

    public func sendTurn(_ req: TurnRequest, onDelta: DeltaSink? = nil) async throws -> TurnResponse {
        let started = ContinuousClock.now

        // Record the request before anything can cancel it.
        let earlier = state.with { s -> [PastTurn] in
            if req.newSession { s.history.removeAll() }
            defer {
                let request = req.images.isEmpty
                    ? req.prompt : "[\(req.images.count) screenshot(s) attached]\n\(req.prompt)"
                s.history = (s.history + [PastTurn(request: request)]).suffix(maxClaudeHistoryTurns)
            }
            return s.history
        }

        let proc = try await takeOrSpawnActive(req.model.trimmed(), req.effort, newSession: req.newSession)
        // Every early exit, also a cancelled turn, ends the process: it may still be answering.
        var keep = false
        defer { if !keep { proc.child.kill() } }

        // Include the full system prompt once on turn 1 (or if it switched mid-session),
        // then omit on follow-up turns so Claude reuses its persistent KV-cached conversation!
        let includeSystem = !req.systemPrompt.isEmpty
            && (proc.turnsSent == 0 || proc.lastSystemPrompt != req.systemPrompt)
        let prompt = (includeSystem ? "\(req.systemPrompt)\n\n" : "")
            + (proc.turnsSent == 0 ? earlierTurnsBlock(earlier) : "") + req.prompt
        let line = buildClaudeUserMessage(prompt, req.images).jsonString + "\n"

        let collector = TurnCollector(onDelta)
        defer { collector.finish() }
        let turn = LiveClaudeProcess.ActiveTurn(collector: collector)
        proc.activeTurn.with { $0 = turn }

        guard try await withTimeout(.seconds(10), { try await proc.child.write(line) }) != nil else {
            throw EvaError("Claude stdin write timed out")
        }
        guard let done = try await withTimeout(.seconds(45), { try await turn.done.value() }) else {
            throw EvaError("Claude took more than 45 seconds to respond")
        }

        var (text, thoughts) = collector.finish()
        if text.isBlank {
            if !done.resultText.isBlank {
                text = done.resultText
            } else if !done.fallbackText.isBlank {
                text = done.fallbackText
            }
        }
        if done.isError {
            throw EvaError("Claude error: \(done.resultText.isBlank ? "Claude returned an error result" : done.resultText)")
        }

        proc.turnsSent += 1
        if includeSystem { proc.lastSystemPrompt = req.systemPrompt }
        keep = proc.child.isAlive
        let reply = text
        let replaced = state.with { s -> LiveClaudeProcess? in
            if !s.history.isEmpty { s.history[s.history.count - 1].reply = reply }
            guard keep else { return nil }
            defer { s.active = proc }
            return s.active
        }
        replaced?.child.kill()
        return TurnResponse(rawText: text, thoughts: thoughts, elapsedMs: started.elapsedMs)
    }

    private func takeActive() -> LiveClaudeProcess? {
        state.with { s in
            defer { s.active = nil }
            return s.active
        }
    }

    private func takeStandby() -> LiveClaudeProcess? {
        state.with { s in
            defer { s.standby = nil }
            return s.standby
        }
    }

    private func takeOrSpawnActive(
        _ model: String, _ effort: ReasoningEffort, newSession: Bool
    ) async throws -> LiveClaudeProcess {
        if let proc = takeActive() {
            if !newSession, proc.matches(model, effort) { return proc }
            await proc.child.shutdown()
        }
        if let proc = takeStandby() {
            if proc.matches(model, effort) {
                log.debug("Using pre-warmed standby Claude stream-json process (0ms spawn!)")
                return proc
            }
            await proc.child.shutdown()
        }
        return try spawn(model, effort)
    }

    /// A running turn is cancelled by cancelling its task, which ends its process.
    public func cancelActiveTurn() { takeActive()?.child.kill() }

    public func shutdown() async {
        await takeActive()?.child.shutdown()
        await takeStandby()?.child.shutdown()
    }
}

/// Tells a new process what happened before it started.
private func earlierTurnsBlock(_ turns: [PastTurn]) -> String {
    if turns.isEmpty { return "" }
    return "[EARLIER IN THIS SESSION: context only, do not repeat these actions]\n"
        + turns.map { "REQUEST: \($0.request)\nYOUR REPLY: \($0.reply ?? "(no reply recorded)")\n" }.joined()
        + "[CURRENT REQUEST]\n"
}

func buildClaudeStreamArgs(_ model: String, _ effort: ReasoningEffort) -> [String] {
    [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages", "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
        "--no-session-persistence", "--system-prompt", compactBasePrompt(), "--effort", effort.asStr,
    ] + (model.isEmpty || model == "default" ? [] : ["--model", model])
}

func buildClaudeUserMessage(_ prompt: String, _ images: [ChatImage]) -> JSONValue {
    let content = images.map(anthropicImage) + [["type": "text", "text": .string(prompt)]]
    return ["type": "user", "message": ["role": "user", "content": .array(content)]]
}

enum ClaudeStreamEvent {
    case thinkingDelta(String)
    case textDelta(String)
    case assistantFallback(String)
    case result(isError: Bool, text: String)
    case other
}

func parseClaudeStreamLine(_ event: JSONValue) -> ClaudeStreamEvent {
    switch event["type"]?.stringValue {
    case "stream_event"?:
        guard let delta = event.at("event", "delta") else { return .other }
        switch delta["type"]?.stringValue {
        case "thinking_delta"?:
            if let text = delta["thinking"]?.stringValue, !text.isEmpty { return .thinkingDelta(text) }
        case "text_delta"?:
            if let text = delta["text"]?.stringValue, !text.isEmpty { return .textDelta(text) }
        default: break
        }
        return .other
    case "assistant"?:
        let blocks = event.at("message", "content")?.arrayValue ?? []
        return .assistantFallback(
            blocks.filter { $0["type"]?.stringValue == "text" }.compactMap { $0["text"]?.stringValue }.joined())
    case "result"?:
        let isError = event["is_error"]?.boolValue == true
            || event["subtype"]?.stringValue == "error_during_execution"
        return .result(isError: isError, text: event["result"]?.stringValue ?? "")
    default:
        return .other
    }
}
