import EvaCore
import Foundation

private struct StandbyThread: Sendable {
    var threadId: String
    var model: String
    var effort: ReasoningEffort
    var systemPrompt: String
}

private struct TurnDone: Sendable {
    var status: String
    var error: String?
    var fallbackText: String
}

private struct ActiveTurn: Sendable {
    var threadId: String
    var turnId: String?
    var collector: TurnCollector
    var fallbackText = ""
    let done = Promise<TurnDone>()
}

/// Persistent warm JSON-RPC 2.0 client for `codex app-server --listen stdio://`.
/// Eliminates cold `codex exec` process spawns (~6-10s/turn), preserves OpenAI prompt KV-cache
/// across turns on a persistent thread, overrides Codex's heavy coding base instructions with
/// Eva's compact system prompt, streams live deltas, and supports instant `turn/interrupt`.
public final class WarmCodexClient: Sendable {
    /// Shared with the output reader, which outlives a cancelled turn.
    fileprivate final class Shared: Sendable {
        struct State {
            var activeTurn: ActiveTurn?
            var activeThreadId: String?
            var activeModel = ""
            var activeEffort = ReasoningEffort.low
            var activeSystemPrompt = ""
            var standby: StandbyThread?
        }
        let state = Locked(State())
        let pending = PendingCalls()
        let turnDone = Notify()

        /// Whoever still waits for the turn gets an error.
        @discardableResult
        func dropActiveTurn() -> ActiveTurn? {
            let turn = state.with { s in
                defer { s.activeTurn = nil }
                return s.activeTurn
            }
            turn?.done.resolve(.failure(EvaError("Codex turn stream closed unexpectedly")))
            return turn
        }
    }

    private let cwd: URL
    private let child: ChildProcess
    private let shared: Shared

    public static func connect(account: UUID?) async throws -> WarmCodexClient {
        let exe = try requireExecutable(.codex)
        return try await connect(exe: exe, env: accountEnv(.codex, id: account))
    }

    static func connect(exe: URL, env: [String: String]) async throws -> WarmCodexClient {
        let plain = ["app-server", "--listen", "stdio://"]
        let fast = plain + ["-c", "notify=[]", "--disable", "plugins", "--disable", "apps"]
        switch try await attempt({ try await connect(exe: exe, env: env, args: fast) }) {
        case .success(let client): return client
        case .failure(let error):
            log.debug("codex app-server fast flags failed (\(errorText(error))); retrying plain stdio://")
            return try await connect(exe: exe, env: env, args: plain)
        }
    }

    private static func connect(exe: URL, env: [String: String], args: [String]) async throws -> WarmCodexClient {
        let client = try WarmCodexClient(exe: exe, env: env, args: args)
        do {
            let info: JSONValue = ["clientInfo": ["name": "Eva-Computer", "version": "0.2.0"]]
            _ = try await client.request("initialize", info, timeout: 12)
        } catch {
            client.child.kill()
            throw withContext("Codex app-server initialize failed", error)
        }
        return client
    }

    private init(exe: URL, env: [String: String], args: [String]) throws {
        cwd = scratchFolder("eva-codex-cwd")
        let shared = Shared()
        self.shared = shared
        do {
            child = try ChildProcess(
                exe: exe, args: args, env: env, cwd: cwd,
                onLine: { line, child in
                    if let msg = StrictJSON.parse(line.trimmed()), msg.objectValue != nil {
                        shared.receive(msg, from: child)
                    }
                },
                onEnd: { shared.processExited() })
        } catch {
            throw withContext("failed to spawn \(exe.path) app-server", error)
        }
    }

    public var isAlive: Bool { child.isAlive }

    public func shutdown() async { await child.shutdown() }

    private static func line(_ id: UInt64, _ method: String, _ params: JSONValue) -> String {
        let message: JSONValue = ["id": .int(Int64(id)), "method": .string(method), "params": params]
        return message.jsonString + "\n"
    }

    private func request(_ method: String, _ params: JSONValue, timeout: Int) async throws -> JSONValue {
        let id = shared.pending.nextId()
        let response = shared.pending.add(id)
        do {
            try await child.write(Self.line(id, method, params))
        } catch {
            try rethrowIfCancelled(error)
            shared.pending.remove(id)
            throw error
        }
        if let result = try await withTimeout(.seconds(timeout), { try await response.value() }) { return result }
        shared.pending.remove(id)
        throw EvaError("Codex app-server '\(method)' timed out after \(timeout)s")
    }

    /// Pre-creates a standby `thread/start` while idle so Turn 1 has 0ms thread startup latency!
    public func prewarmSession(model: String, effort: ReasoningEffort, systemPrompt: String) async throws {
        let model = normalizeCodexModel(model)
        let ready = shared.state.with { s in
            s.standby.map { $0.model == model && $0.effort == effort && $0.systemPrompt == systemPrompt } ?? false
        }
        if ready { return }
        let tid = try await createThread(model, systemPrompt)
        shared.state.with {
            $0.standby = StandbyThread(threadId: tid, model: model, effort: effort, systemPrompt: systemPrompt)
        }
    }

    private func createThread(_ model: String, _ systemPrompt: String) async throws -> String {
        var params: [String: JSONValue] = [
            "cwd": .string(cwd.path),
            "ephemeral": true,
            "approvalPolicy": "never",
            "sandbox": "read-only",
            "personality": "none",
            "baseInstructions": .string(codexBaseInstructions(systemPrompt)),
            "config": ["notify": [], "mcp_servers": [:]],
        ]
        if !model.isEmpty, model != "default" { params["model"] = .string(model) }
        let response: JSONValue
        do {
            response = try await request("thread/start", .object(params), timeout: 20)
        } catch {
            throw withContext("Codex thread/start failed", error)
        }
        guard let tid = response.at("thread", "id")?.stringValue else {
            throw EvaError("Codex thread/start returned no thread.id")
        }
        return tid
    }

    public func cancelActiveTurn() {
        // Detach immediately (<1ms) so mid-way Stop or voice redirect NEVER blocks waiting
        // 450-900ms for the old turn to drain. Any late deltas/completions for the detached
        // thread are safely ignored by the stdout reader, and the very next turn pops our
        // pre-warmed standby thread with 0ms setup overhead!
        let detached = shared.dropActiveTurn()
        shared.state.with { $0.activeThreadId = nil }
        shared.turnDone.notifyWaiters()
        if let detached, let turnId = detached.turnId {
            child.send(Self.line(
                shared.pending.nextId(), "turn/interrupt",
                ["threadId": .string(detached.threadId), "turnId": .string(turnId)]))
        }
    }

    private func waitForInflightDrain(_ maxWait: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + maxWait
        while true {
            let done = shared.turnDone.notified()
            if shared.state.with({ $0.activeTurn == nil }) { return true }
            let left = deadline - .now
            if left <= .zero { return false }
            if try await withTimeout(left, { try await done.value() }) == nil {
                return shared.state.with { $0.activeTurn == nil }
            }
        }
    }

    public func sendTurn(_ req: TurnRequest, onDelta: DeltaSink? = nil) async throws -> TurnResponse {
        let started = ContinuousClock.now
        let model = normalizeCodexModel(req.model)

        var forceNewThread = req.newSession
        if !forceNewThread, try await !waitForInflightDrain(.milliseconds(750)) {
            log.info("Previous Codex turn still draining after 750ms; rotating to fresh thread")
            forceNewThread = true
        }

        var attempts = 0
        while true {
            attempts += 1
            let (threadId, inlineSystemPrompt) = try await threadForTurn(req, model, forceNew: forceNewThread)
            let prompt = inlineSystemPrompt ? "\(req.systemPrompt)\n\n\(req.prompt)" : req.prompt

            let collector = TurnCollector(onDelta)
            defer { collector.finish() }
            let turn = ActiveTurn(threadId: threadId, collector: collector)
            shared.dropActiveTurn()
            shared.state.with { $0.activeTurn = turn }

            var params: [String: JSONValue] = [
                "threadId": .string(threadId),
                "effort": .string(req.effort.asStr),
                "summary": .string(codexReasoningSummary(req.effort)),
                "input": .array(buildTurnInputs(prompt, req.images)),
            ]
            if !model.isEmpty, model != "default" { params["model"] = .string(model) }

            switch try await attempt({ try await request("turn/start", .object(params), timeout: 15) }) {
            case .success(let response):
                if let turnId = response.at("turn", "id")?.stringValue {
                    shared.state.with { if $0.activeTurn?.threadId == threadId { $0.activeTurn?.turnId = turnId } }
                }
            case .failure(let error):
                shared.dropActiveTurn()
                shared.turnDone.notifyWaiters()
                if attempts < 2 {
                    log.warning("Codex turn/start failed on attempt 1 (\(errorText(error))); rotating to fresh thread")
                    forceNewThread = true
                    continue
                }
                throw error
            }

            guard let done = try await withTimeout(.seconds(45), { try await turn.done.value() }) else {
                cancelActiveTurn()
                await shutdown()
                throw EvaError("Codex took more than 45 seconds to respond")
            }

            var (text, thoughts) = collector.finish()
            if text.isBlank, !done.fallbackText.isBlank { text = done.fallbackText }
            if done.status == "failed", text.isBlank {
                let message = done.error ?? "Codex turn failed without output"
                if attempts < 2, isRetryableThreadError(message) {
                    forceNewThread = true
                    continue
                }
                throw EvaError("Codex turn failed: \(message)")
            }
            return TurnResponse(rawText: text, thoughts: thoughts, elapsedMs: started.elapsedMs)
        }
    }

    /// The active thread, or a standby or new one. The system prompt goes inline when it changed
    /// on an existing thread.
    private func threadForTurn(
        _ req: TurnRequest, _ model: String, forceNew: Bool
    ) async throws -> (id: String, inlineSystemPrompt: Bool) {
        let reused = shared.state.with { s -> (String, Bool)? in
            let modelChanged = !s.activeModel.isEmpty && s.activeModel != model
            guard !forceNew, !modelChanged, let tid = s.activeThreadId else { return nil }
            s.activeEffort = req.effort
            // If mode instructions switched mid-task (e.g. PAINT_PLAN -> PAINT_REVIEW),
            // keep the warm KV-cached thread and prepend the new contract cleanly!
            let changed = s.activeSystemPrompt != req.systemPrompt
            s.activeSystemPrompt = req.systemPrompt
            return (tid, changed && !req.systemPrompt.isEmpty)
        }
        if let reused { return reused }

        let ready = shared.state.with { s -> String? in
            guard let standby = s.standby, standby.model == model, standby.systemPrompt == req.systemPrompt
            else { return nil }
            s.standby = nil
            return standby.threadId
        }
        let tid: String
        if let ready {
            log.debug("Using pre-warmed standby Codex thread (0ms setup!)")
            tid = ready
        } else {
            tid = try await createThread(model, req.systemPrompt)
        }
        shared.state.with { s in
            s.activeThreadId = tid
            s.activeModel = model
            s.activeEffort = req.effort
            s.activeSystemPrompt = req.systemPrompt
        }
        return (tid, false)
    }
}

extension WarmCodexClient.Shared {
    func receive(_ msg: JSONValue, from child: ChildProcess) {
        let method = msg["method"]?.stringValue
        if let id = msg["id"] {
            // 1. Server -> client RPC request: immediately decline approvals / native tool calls
            //    so Codex never stalls or runs local shell commands.
            if let method {
                child.send(buildServerRequestReply(id, method).jsonString + "\n")
                return
            }
            // 2. Response to one of our JSON-RPC requests
            if let id = id.uintValue {
                guard let call = pending.remove(id) else { return }
                if let error = msg["error"] {
                    call.resolve(.failure(EvaError(error["message"]?.stringValue ?? "Codex app-server error")))
                } else {
                    call.resolve(.success(msg["result"] ?? .null))
                }
                return
            }
        }

        // 3. Server notifications (streaming text, reasoning, turn lifecycle)
        guard let method else { return }
        let params = msg["params"] ?? .null
        let threadId = params["threadId"]?.stringValue ?? ""
        func stream(_ delta: (String) -> TurnDelta) {
            guard let text = params["delta"]?.stringValue, !text.isEmpty else { return }
            let collector = state.with { $0.activeTurn?.threadId == threadId ? $0.activeTurn?.collector : nil }
            collector?.push(delta(text))
        }
        switch method {
        case "turn/started":
            guard let turnId = params.at("turn", "id")?.stringValue else { return }
            state.with { s in
                if let turn = s.activeTurn, turn.threadId == threadId, turn.turnId == nil {
                    s.activeTurn?.turnId = turnId
                }
            }
        case "item/agentMessage/delta": stream(TurnDelta.text)
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta": stream(TurnDelta.thought)
        case "item/completed":
            guard params.at("item", "type")?.stringValue == "agentMessage",
                  let text = params.at("item", "text")?.stringValue, !text.isEmpty else { return }
            state.with { if $0.activeTurn?.threadId == threadId { $0.activeTurn?.fallbackText = text } }
        case "turn/completed":
            let completedId = params.at("turn", "id")?.stringValue
            let finished = state.with { s -> ActiveTurn? in
                guard let turn = s.activeTurn, turn.threadId == threadId else { return nil }
                if let expected = turn.turnId, let completedId, expected != completedId { return nil }
                s.activeTurn = nil
                return turn
            }
            guard let finished else { return }
            let error = params.at("turn", "error").flatMap { e in
                e.isNull ? nil : e["message"]?.stringValue ?? e.jsonString
            }
            finished.done.resolve(.success(TurnDone(
                status: params.at("turn", "status")?.stringValue ?? "completed", error: error,
                fallbackText: finished.fallbackText)))
            turnDone.notifyWaiters()
        default: break
        }
    }

    /// Fails any remaining waiters if app-server exited unexpectedly.
    func processExited() {
        pending.close(EvaError("Codex app-server process exited"))
        let turn = state.with { s in
            defer { s.activeTurn = nil }
            return s.activeTurn
        }
        guard let turn else { return }
        turn.done.resolve(.success(TurnDone(
            status: "failed", error: "Codex app-server exited before turn completed", fallbackText: turn.fallbackText)))
        turnDone.notifyWaiters()
    }
}

private func normalizeCodexModel(_ model: String) -> String {
    let trimmed = model.trimmed()
    return trimmed.isEmpty || trimmed.equalsIgnoringASCIICase("default") ? "gpt-6-luna" : trimmed
}

func codexReasoningSummary(_ effort: ReasoningEffort) -> String { effort == .low ? "none" : "concise" }

func codexBaseInstructions(_ systemPrompt: String) -> String {
    let contract = "Produce ONLY one raw JSON object for the external Eva \(Paths.os) desktop runner. Eva executes all desktop actions after you respond. Never invoke built-in shell, file, patch, or MCP tools."
    return systemPrompt.isBlank ? contract : "\(contract)\n\n\(systemPrompt)"
}

func buildTurnInputs(_ prompt: String, _ images: [ChatImage]) -> [JSONValue] {
    images.map { img in
        [
            "type": "image",
            "url": .string("data:\(img.mimeType);base64,\(img.base64Data)"),
            "detail": img.base64Data.utf8.count <= 24_000 ? "low" : "high",
        ]
    } + [["type": "text", "text": .string(prompt)]]
}

func buildServerRequestReply(_ id: JSONValue, _ method: String) -> JSONValue {
    switch method {
    case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
        ["id": id, "result": ["decision": "decline"]]
    case "execCommandApproval", "applyPatchApproval":
        ["id": id, "result": ["decision": "denied"]]
    case "item/permissions/requestApproval":
        ["id": id, "result": ["permissions": [:]]]
    case "mcpServer/elicitation/request":
        ["id": id, "result": ["action": "decline"]]
    case "item/tool/call":
        ["id": id, "result": [
            "contentItems": [[
                "type": "input_text",
                "text": "Built-in CLI tools are disabled. Return ONLY one raw JSON object for Eva.",
            ]],
            "success": false,
        ]]
    default:
        ["id": id, "error": ["code": -32601, "message": "Unsupported server request in Eva desktop planner"]]
    }
}

private func isRetryableThreadError(_ message: String) -> Bool {
    let low = message.asciiLowercased()
    return ["in progress", "busy", "interrupted", "thread not found"].contains { low.containsText($0) }
}
