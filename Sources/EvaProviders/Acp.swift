import EvaCore
import Foundation

private struct StandbySession: Sendable {
    var systemPrompt: String
    var sessionId: String
    var model: String
    var effort: ReasoningEffort
}

/// Persistent warm JSON-RPC 2.0 ACP client (e.g. `agy acp`, `opencode acp`, `cursor-agent acp`).
/// Keeps the child process, auth, AND a pre-configured standby session warm for 0ms first-turn setup!
public final class WarmAcpClient: @unchecked Sendable {
    /// Shared with the output reader, which outlives a cancelled turn.
    fileprivate final class Shared: Sendable {
        struct State {
            var streams: [String: TurnCollector] = [:]
            /// JSON-RPC request ID of an in-flight `session/prompt` (0 = none). Cleared when its
            /// response arrives — even if the caller cancelled the turn on user cancel/steer — so
            /// the next prompt never collides with a cancelling turn.
            var inflightPromptId: UInt64 = 0
            var activeSessionId: String?
            var standby: StandbySession?
            var currentModel = ""
            var currentEffort = ReasoningEffort.low
        }
        let state = Locked(State())
        let pending = PendingCalls()
        let promptDone = Notify()

        func promptEnded(_ id: UInt64) {
            let ended = state.with { s in
                guard s.inflightPromptId == id else { return false }
                s.inflightPromptId = 0
                return true
            }
            if ended { promptDone.notifyWaiters() }
        }

        func clearInflight() {
            state.with { $0.inflightPromptId = 0 }
            promptDone.notifyWaiters()
        }
    }

    private let kind: ProviderKind
    private let cwd: URL
    private let child: ChildProcess
    private let shared: Shared
    /// Only set while connecting.
    private var supportsSysPromptAppend = false

    public static func connect(_ kind: ProviderKind, account: UUID?) async throws -> WarmAcpClient {
        let exe = try requireExecutable(kind)
        return try await connect(kind, exe: exe, env: accountEnv(kind, id: account))
    }

    static func connect(_ kind: ProviderKind, exe: URL, env: [String: String]) async throws -> WarmAcpClient {
        let client = try WarmAcpClient(kind, exe: exe, env: env)
        do {
            let info = try await client.request("initialize", acpInitializeParams, timeout: 15)
            client.supportsSysPromptAppend = info
                .at("agentCapabilities", "_meta", "antigravity", "systemPrompt", "append")?.boolValue ?? false
            if kind == .antigravity {
                do {
                    _ = try await client.request("authenticate", ["methodId": "oauth-personal"], timeout: 15)
                } catch {
                    throw withContext("Antigravity ACP authenticate failed — run `agy login`", error)
                }
            }
        } catch {
            client.child.kill()
            throw error
        }
        return client
    }

    private init(_ kind: ProviderKind, exe: URL, env: [String: String]) throws {
        self.kind = kind
        cwd = scratchFolder("eva-acp-cwd")
        let shared = Shared()
        self.shared = shared
        do {
            child = try ChildProcess(
                exe: exe, args: ["acp"], env: env, cwd: cwd,
                onLine: { line, child in
                    if let msg = StrictJSON.parse(line.trimmed()), msg.objectValue != nil {
                        shared.receive(msg, from: child)
                    }
                },
                onEnd: {
                    // Fail any remaining waiters if child exited
                    shared.clearInflight()
                    shared.pending.close(EvaError("ACP process exited"))
                })
        } catch {
            throw withContext("failed to spawn \(exe.path) acp", error)
        }
    }

    public var isAlive: Bool { child.isAlive }

    public func shutdown() async { await child.shutdown() }

    func request(_ method: String, _ params: JSONValue, timeout: Int, isPrompt: Bool = false) async throws -> JSONValue {
        let id = shared.pending.nextId()
        if isPrompt { shared.state.with { $0.inflightPromptId = id } }
        let response = shared.pending.add(id)
        do {
            try await child.write(rpcLine(method, params, id: id))
        } catch {
            try rethrowIfCancelled(error)
            if isPrompt { shared.promptEnded(id) }
            shared.pending.remove(id)
            throw error
        }

        if let result = try await withTimeout(.seconds(timeout), { try await response.value() }) { return result }
        shared.pending.remove(id)
        if isPrompt {
            // Inform the server to cancel the timed-out prompt, and if it hung, tear down
            // the wedged child process so ProviderEngine auto-reconnects cleanly on retry.
            if let sid = shared.state.with({ $0.activeSessionId }) {
                let cancel = rpcLine("session/cancel", ["sessionId": .string(sid)])
                _ = try? await withTimeout(.milliseconds(400)) { [child] in try await child.write(cancel) }
            }
            shared.clearInflight()
            await shutdown()
        }
        throw EvaError("ACP request '\(method)' timed out after \(timeout)s")
    }

    public func cancelActiveTurn() {
        // Detach active session immediately (<1ms) and send `session/cancel` without waiting, so
        // mid-way Stop or voice redirect never stalls 800-1300ms waiting on the cancelled turn.
        // Trailing chunks for the detached sessionId are dropped, and the next turn seamlessly
        // pops the pre-warmed standby session in 0ms!
        let detached = shared.state.with { s -> String? in
            defer { s.activeSessionId = nil }
            if let sid = s.activeSessionId { s.streams.removeValue(forKey: sid) }
            return s.activeSessionId
        }
        shared.clearInflight()
        if let detached { child.send(rpcLine("session/cancel", ["sessionId": .string(detached)])) }
    }

    private func waitForInflightDrain(_ maxWait: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + maxWait
        while true {
            let done = shared.promptDone.notified()
            if shared.state.with({ $0.inflightPromptId }) == 0 { return true }
            let left = deadline - .now
            if left <= .zero { return false }
            if try await withTimeout(left, { try await done.value() }) == nil {
                return shared.state.with { $0.inflightPromptId } == 0
            }
        }
    }

    /// Pre-creates and configures a fresh ACP session while idle so the next voice/text command
    /// skips `session/new` + `session/set_model` + `set_config_option` (~1.2s saved per task!).
    public func prewarmSession(model: String, effort: ReasoningEffort, systemPrompt: String) async throws {
        let inferred = inferEffort(model) ?? effort
        let ready = shared.state.with { s in
            s.standby.map { $0.model == model && $0.effort == inferred && $0.systemPrompt == systemPrompt } ?? false
        }
        if ready { return }
        let sid = try await createConfiguredSession(model, effort, systemPrompt, updateActiveState: false)
        shared.state.with {
            $0.standby = StandbySession(systemPrompt: systemPrompt, sessionId: sid, model: model, effort: inferred)
        }
    }

    private func createConfiguredSession(
        _ model: String, _ effort: ReasoningEffort, _ systemPrompt: String, updateActiveState: Bool
    ) async throws -> String {
        var params: [String: JSONValue] = ["cwd": .string(cwd.path), "mcpServers": []]
        if kind == .antigravity, supportsSysPromptAppend, !systemPrompt.isEmpty {
            params["_meta"] = ["antigravity": ["systemPrompt": ["append": .string(systemPrompt)]]]
        }
        let session = try await request("session/new", .object(params), timeout: 20)
        guard let sid = session["sessionId"]?.stringValue else {
            throw EvaError("ACP session/new returned no sessionId")
        }
        try await applyModelAndEffort(sid, model, effort, session, updateActiveState: updateActiveState)
        return sid
    }

    private func promptText(_ systemPrompt: String, _ prompt: String) -> String {
        !supportsSysPromptAppend && !systemPrompt.isEmpty ? "\(systemPrompt)\n\n\(prompt)" : prompt
    }

    /// Sends one `session/prompt` and collects what the session streams until the response.
    private func prompt(
        _ sid: String, _ blocks: [JSONValue], timeout: Int, isMainTurn: Bool, onDelta: DeltaSink?
    ) async throws -> (text: String, thoughts: String) {
        let collector = TurnCollector(onDelta)
        shared.state.with { $0.streams[sid] = collector }
        defer {
            shared.state.with { s in if s.streams[sid] === collector { s.streams.removeValue(forKey: sid) } }
            collector.finish()
        }
        let result = try await request(
            "session/prompt", ["sessionId": .string(sid), "prompt": .array(blocks)], timeout: timeout,
            isPrompt: isMainTurn)
        var (text, thoughts) = collector.finish()
        if text.isBlank, let fallback = result["text"]?.stringValue { text = fallback }
        return (text, thoughts)
    }

    /// Runs an isolated, non-blocking sidecar prompt on a separate ACP `sessionId` over the same
    /// already-authenticated ACP process (used for background pre-compaction while the main session
    /// keeps executing). Never touches the active session, standby session or in-flight prompt.
    public func runSidecarPrompt(
        model: String, effort: ReasoningEffort, systemPrompt: String, prompt: String
    ) async throws -> String {
        let sid = try await createConfiguredSession(model, effort, systemPrompt, updateActiveState: false)
        let blocks: [JSONValue] = [["type": "text", "text": .string(promptText(systemPrompt, prompt))]]
        return try await self.prompt(sid, blocks, timeout: 20, isMainTurn: false, onDelta: nil).text.trimmed()
    }

    public func sendTurn(_ req: TurnRequest, onDelta: DeltaSink? = nil) async throws -> TurnResponse {
        let started = ContinuousClock.now

        // If a previous prompt is still cancelling on the active session, wait briefly for it to
        // drain. If it still hasn't settled, seamlessly rotate to a fresh/standby session instead
        // of hitting "the running prompt is being cancelled; wait for it to finish".
        var forceNewSession = req.newSession
        if !forceNewSession, try await !waitForInflightDrain(.milliseconds(850)) {
            log.info("Previous ACP prompt still cancelling after 850ms; rotating to fresh session cleanly")
            forceNewSession = true
        }

        var attempts = 0
        while true {
            attempts += 1
            let (sid, isNew) = try await sessionForTurn(req, forceNew: forceNewSession)
            let text = isNew ? promptText(req.systemPrompt, req.prompt) : req.prompt
            var blocks: [JSONValue] = [["type": "text", "text": .string(text)]]
            for img in req.images {
                blocks.append(["type": "image", "mimeType": .string(img.mimeType), "data": .string(img.base64Data)])
            }
            let timeout = req.effort == .low && req.images.isEmpty ? 22 : 45

            do {
                let (text, thoughts) = try await prompt(sid, blocks, timeout: timeout, isMainTurn: true, onDelta: onDelta)
                return TurnResponse(rawText: text, thoughts: thoughts, elapsedMs: started.elapsedMs)
            } catch {
                try rethrowIfCancelled(error)
                guard attempts < 3, isSessionBusyOrCancelling(error) else { throw freeLimitError(error, req.model) }
                log.warning("ACP session busy/cancelling on attempt \(attempts) (\(errorText(error))); recovering cleanly")
                if attempts == 1 {
                    // First retry: briefly wait for cancellation to settle on same session
                    if try await !waitForInflightDrain(.milliseconds(350)) {
                        try await Task.sleep(for: .milliseconds(200))
                    }
                } else {
                    // Second retry: switch seamlessly to a fresh/standby ACP session
                    forceNewSession = true
                    shared.state.with { $0.inflightPromptId = 0 }
                }
            }
        }
    }

    /// The active session with the requested model, or a standby or new one.
    private func sessionForTurn(_ req: TurnRequest, forceNew: Bool) async throws -> (id: String, isNew: Bool) {
        let active = shared.state.with { ($0.activeSessionId, $0.currentModel, $0.currentEffort) }
        if !forceNew, let sid = active.0 {
            if active.1 != req.model || active.2 != req.effort {
                try await applyModelAndEffort(sid, req.model, req.effort, .null, updateActiveState: true)
            }
            return (sid, false)
        }

        let inferred = inferEffort(req.model) ?? req.effort
        let ready = shared.state.with { s -> String? in
            guard let standby = s.standby, standby.model == req.model, standby.effort == inferred,
                  standby.systemPrompt == req.systemPrompt else { return nil }
            s.standby = nil
            s.currentModel = req.model
            s.currentEffort = inferred
            return standby.sessionId
        }
        let sid: String
        if let ready {
            log.debug("Using pre-warmed standby ACP session (0ms setup!)")
            sid = ready
        } else {
            sid = try await createConfiguredSession(req.model, req.effort, req.systemPrompt, updateActiveState: true)
        }
        shared.state.with { $0.activeSessionId = sid }
        return (sid, true)
    }

    private func freeLimitError(_ error: Error, _ model: String) -> Error {
        let low = errorText(error).asciiLowercased()
        guard kind == .openCode, low.containsText("provider.free-limit") || low.containsText("free usage limit")
        else { return error }
        let chosen = model.isBlank ? "opencode/big-pickle" : model.trimmed()
        return EvaError("OpenCode free-tier model '\(chosen)' hit its temporary free limit. Select one of your connected OpenCode models (e.g. opencode-go/* or your configured provider) in Settings → Model.")
    }

    private func setConfigOption(_ sid: String, _ id: String, _ value: String, timeout: Int) async throws {
        _ = try await request(
            "session/set_config_option",
            ["sessionId": .string(sid), "configId": .string(id), "value": .string(value)], timeout: timeout)
    }

    private func applyModelAndEffort(
        _ sid: String, _ model: String, _ effort: ReasoningEffort, _ session: JSONValue, updateActiveState: Bool
    ) async throws {
        let baseFamily = stripEffortSuffix(model)
        let explicitEffort = inferEffort(model)
        let effort = explicitEffort ?? effort
        let isOrchestrator = baseFamily.containsText("orchestrator")

        // Build candidate combined modelId when the caller passed a clean base model like "gemini-helium"
        let combinedId = explicitEffort == nil && kind == .antigravity && !isOrchestrator
            ? "\(baseFamily)-\(effort.asStr)" : model

        let options = session["configOptions"]?.arrayValue ?? []
        let currentModel = session.at("models", "currentModelId")?.stringValue
            ?? options.lazy.compactMap { option in
                option["category"]?.stringValue == "model" || option["id"]?.stringValue == "model"
                    ? option["currentValue"]?.stringValue : nil
            }.first ?? ""

        if !model.isEmpty, model != "default", currentModel != combinedId {
            if kind == .openCode {
                // OpenCode ACP selects models strictly via `session/set_config_option("model", ...)`
                // (never `session/set_model`). Preserve exact model IDs (e.g. `opencode-go/gpt-6-luna`).
                var result = try await attempt { try await setConfigOption(sid, "model", model, timeout: 6) }
                if case .failure = result, baseFamily != model {
                    result = try await attempt { try await setConfigOption(sid, "model", baseFamily, timeout: 6) }
                }
                if case .failure(let error) = result {
                    throw EvaError("Model \(model) unavailable in OpenCode. Choose a working model in Settings. \(errorText(error))")
                }
            } else {
                // Try combined variant modelId first (e.g. "gemini-helium-low" / "gemini-4-neon-medium"), then the
                // base modelId, then config option `model` (e.g. Orchestrator or newer ACP schemas)
                func setModel(_ id: String, timeout: Int) async throws {
                    _ = try await request(
                        "session/set_model", ["sessionId": .string(sid), "modelId": .string(id)], timeout: timeout)
                }
                var result = try await attempt { try await setModel(combinedId, timeout: 8) }
                if case .failure = result, combinedId != baseFamily {
                    result = try await attempt { try await setModel(baseFamily, timeout: 6) }
                }
                if case .failure = result {
                    result = try await attempt { try await setConfigOption(sid, "model", baseFamily, timeout: 6) }
                }
                if case .failure(let error) = result {
                    throw EvaError("Model \(model) unavailable. Choose a working model in Settings. \(errorText(error))")
                }
            }
        }

        // Apply thought_level / reasoning effort ONLY if the server advertises it (OpenCode v2.6 does not)
        let effortOption = options.first { option in
            let id = option["id"]?.stringValue ?? ""
            return option["category"]?.stringValue == "thought_level" || id.containsText("thought")
                || id.containsText("effort")
        }
        let effortId = effortOption.map { $0["id"]?.stringValue ?? "" } ?? "thought_level"
        let currentEffort = effortOption?["currentValue"]?.stringValue ?? ""
        if effortOption != nil || kind != .openCode, !isOrchestrator,
           !currentEffort.equalsIgnoringASCIICase(effort.asStr) {
            _ = try await attempt { try await setConfigOption(sid, effortId, effort.asStr, timeout: 5) }
        }

        if updateActiveState {
            shared.state.with {
                $0.currentModel = kind == .openCode ? model : baseFamily
                $0.currentEffort = effort
            }
        }
    }
}

extension WarmAcpClient.Shared {
    /// Dispatches JSON-RPC responses, per-session streaming `session/update` notifications, and
    /// rejects unsolicited native tool permissions.
    func receive(_ msg: JSONValue, from child: ChildProcess) {
        let method = msg["method"]?.stringValue
        if let id = msg["id"] {
            if let method {
                // Server -> client RPC request (e.g. session/request_permission): deny cleanly so agy
                // never runs shell/file tools itself!
                if method == "session/request_permission" {
                    let reply: JSONValue = ["jsonrpc": "2.0", "id": id, "result": permissionDenied(msg)]
                    child.send(reply.jsonString + "\n")
                }
                return
            }
            // Response to our request
            if let id = id.uintValue {
                promptEnded(id)
                guard let call = pending.remove(id) else { return }
                if let error = msg["error"] {
                    let message = error["message"]?.stringValue ?? "ACP error"
                    let name = error.at("data", "errorName")?.stringValue ?? ""
                    call.resolve(.failure(EvaError(name.isEmpty ? message : "\(message) [\(name)]")))
                } else {
                    call.resolve(.success(msg["result"] ?? .null))
                }
                return
            }
        }

        // Notification: session/update (routed strictly by `params.sessionId` so a concurrent
        // background pre-compaction sidecar session NEVER mixes chunks into the main session!)
        guard method == "session/update", let params = msg["params"] else { return }
        let update = params["update"] ?? params
        guard let text = update.at("content", "text")?.stringValue, !text.isEmpty else { return }
        let target = (params["sessionId"] ?? params.at("update", "sessionId"))?.stringValue
        let stream = state.with { s in (target ?? s.activeSessionId).flatMap { s.streams[$0] } }
        switch (update["sessionUpdate"] ?? update["type"])?.stringValue {
        case "agent_thought_chunk"?: stream?.push(.thought(text))
        case "agent_message_chunk"?: stream?.push(.text(text))
        default: break
        }
    }

    private func permissionDenied(_ msg: JSONValue) -> JSONValue {
        let reject = msg.at("params", "options")?.arrayValue?.first { $0["kind"]?.stringValue == "reject_once" }
        guard let option = reject?["optionId"]?.stringValue else { return ["outcome": ["outcome": "cancelled"]] }
        return ["outcome": ["outcome": "selected", "optionId": .string(option)]]
    }
}

private func rpcLine(_ method: String, _ params: JSONValue, id: UInt64? = nil) -> String {
    var message: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method), "params": params]
    if let id { message["id"] = .int(Int64(id)) }
    return JSONValue.object(message).jsonString + "\n"
}

/// An empty working folder, so a CLI never picks up a project.
func scratchFolder(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .notDirectory)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func isSessionBusyOrCancelling(_ error: Error) -> Bool {
    let msg = errorText(error).asciiLowercased()
    return [
        "being cancelled", "being canceled", "wait for it to finish", "already running", "prompt in progress",
        "can't add this prompt",
    ].contains { msg.containsText($0) }
}

func stripEffortSuffix(_ model: String) -> String {
    for suffix in ["-low", "-medium", "-high", "-xhigh"] {
        if let base = model.strippingSuffix(suffix) { return String(base) }
    }
    return model
}

func inferEffort(_ model: String) -> ReasoningEffort? {
    let l = model.asciiLowercased()
    return [ReasoningEffort.xhigh, .high, .medium, .low].first {
        l.endsWith("-\($0.asStr)") || l.containsText("(\($0.asStr))")
    }
}
