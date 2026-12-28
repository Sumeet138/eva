import EvaCore
import Foundation

struct CliTurnOptions: Sendable {
    /// For session-capable CLIs like Grok (`--session-id` / `--resume`).
    var resumeSession: (id: String, resuming: Bool)?
    /// Optional cancel signal that immediately aborts the child process on Stop/steer.
    var cancel: Notify?
}

/// Executes a turn via non-ACP subscription CLI (`codex exec`, `claude -p --output-format stream-json`,
/// `opencode run`, `cursor-agent -p`, `grok`, `pi`).
public func runCliTurn(
    _ kind: ProviderKind, account: UUID?, req: TurnRequest, onDelta: DeltaSink? = nil
) async throws -> TurnResponse {
    try await runCliTurn(kind, account: account, req: req, onDelta: onDelta, options: CliTurnOptions())
}

func runCliTurn(
    _ kind: ProviderKind, account: UUID?, req: TurnRequest, onDelta: DeltaSink?, options: CliTurnOptions
) async throws -> TurnResponse {
    let exe = try requireExecutable(kind)
    return try await runCliTurn(
        kind, exe: exe, env: accountEnv(kind, id: account), req: req, onDelta: onDelta, options: options)
}

func requireExecutable(_ kind: ProviderKind) throws -> URL {
    let command = commandForProvider(kind)
    guard let exe = resolveExecutable(command) else { throw EvaError("CLI '\(command)' not found in PATH") }
    return exe
}

func runCliTurn(
    _ kind: ProviderKind, exe: URL, env: [String: String], req: TurnRequest, onDelta: DeltaSink?,
    options: CliTurnOptions
) async throws -> TurnResponse {
    let started = ContinuousClock.now
    let workdir = FileManager.default.temporaryDirectory.appending(path: "eva-cli-\(UUID().hyphenated)")
    try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
    // Also dispose of temporary screen captures when a steer cancels this turn.
    defer { try? FileManager.default.removeItem(at: workdir) }

    var combined = req.systemPrompt.isEmpty ? req.prompt : "\(req.systemPrompt)\n\n\(req.prompt)"
    if kind == .codex {
        combined = "Produce the JSON input for a separate \(Paths.os) program. Its actions are implemented by Eva after you respond. Do not call CLI tools.\n\(combined)"
    }
    let args = try cliArguments(kind, req, combinedPrompt: combined, session: options.resumeSession, workdir: workdir)

    let output = CliOutput(kind, onDelta)
    let child: ChildProcess
    do {
        child = try ChildProcess(
            exe: exe, args: args, env: env, cwd: workdir,
            onLine: { line, _ in output.accept(line) }, onEnd: { output.done.resolve(.success(())) })
    } catch {
        throw withContext("spawn \(exe.path) failed", error)
    }
    defer {
        child.kill()
        output.collector.finish()
    }

    if kind != .grok {
        let prompt = combined
        guard try await withTimeout(.seconds(10), { try await child.write(prompt) }) != nil else {
            throw EvaError("Provider did not accept its prompt in time: deadline has elapsed")
        }
    }
    child.closeInput()

    let cancel = options.cancel?.notified()
    let watcher = Task {
        guard let cancel else { return }
        try await cancel.value()
        output.done.resolve(.failure(EvaError("\(kind.shortName) turn cancelled")))
    }
    defer { watcher.cancel() }

    guard try await withTimeout(.seconds(45), { try await output.done.value() }) != nil else {
        throw EvaError("Provider took more than 45 seconds to respond: deadline has elapsed")
    }
    guard let status = try await withTimeout(.seconds(3), { try await child.exit.value() }) else {
        throw EvaError("Provider did not close after returning its response: deadline has elapsed")
    }
    let (text, thoughts) = output.collector.finish()
    if status != .code(0), text.isBlank {
        throw EvaError("\(kind.shortName) exited with \(status). Check sign-in under Settings → Providers.")
    }
    return TurnResponse(rawText: text, thoughts: thoughts, elapsedMs: started.elapsedMs)
}

func cliArguments(
    _ kind: ProviderKind, _ req: TurnRequest, combinedPrompt: String, session: (id: String, resuming: Bool)?,
    workdir: URL
) throws -> [String] {
    let model = req.model.isEmpty || req.model == "default" ? [] : ["--model", req.model]
    let effort = req.effort.asStr
    switch kind {
    case .codex:
        // Materialize images to temp files for Codex `--image`
        var images: [String] = []
        for (i, img) in req.images.enumerated() {
            guard let bytes = Data(base64Encoded: img.base64Data) else { continue }
            let file = workdir.appending(path: "screen-\(i + 1).\(img.mimeType.containsText("png") ? "png" : "jpg")")
            if (try? bytes.write(to: file)) != nil { images += ["--image", file.path] }
        }
        return ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--ephemeral", "-c",
                "model_reasoning_effort=\"\(effort)\""] + images + model + ["-"]
    case .claude:
        return ["-p", "--tools", "", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
                "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--effort", effort] + model
    case .openCode:
        return ["run", "--format", "json"] + model
    case .cursor:
        return ["-p", "--output-format", "text"] + model
    case .grok:
        let promptFile = workdir.appending(path: "task.txt")
        let prompt = session?.resuming == true ? req.prompt : combinedPrompt
        try Data(prompt.utf8).write(to: promptFile)
        var args = ["--tools", "", "--disable-web-search", "--no-memory", "--no-plan", "--no-subagents",
                    "--reasoning-effort", effort, "--prompt-file", promptFile.path]
        if let session {
            args += session.resuming
                ? ["--resume", session.id]
                : ["--session-id", session.id, "--system-prompt-override", compactBasePrompt()]
        }
        return args + model
    case .pi:
        return ["--print", "--no-tools", "--thinking", effort] + model
    default:
        throw EvaError("unsupported CLI provider \(kind.displayName)")
    }
}

/// Reads the output format of each CLI.
private final class CliOutput: Sendable {
    let collector: TurnCollector
    let done = Promise<Void>()
    private let kind: ProviderKind
    private let gotText = AtomicFlag()

    init(_ kind: ProviderKind, _ onDelta: DeltaSink?) {
        self.kind = kind
        // Only Claude streams deltas here; the others report their text at the end.
        collector = TurnCollector(kind == .claude ? onDelta : nil)
    }

    func accept(_ line: String) {
        switch kind {
        case .claude:
            guard let event = StrictJSON.parse(line.trimmed()) else { return }
            switch parseClaudeStreamLine(event) {
            case .thinkingDelta(let t): collector.push(.thought(t))
            case .textDelta(let t):
                gotText.store(true)
                collector.push(.text(t))
            case .result(_, let text) where !gotText.load():
                // Not a delta: the caller only gets it as the final text.
                gotText.store(!text.isEmpty)
                collector.append(text)
            default: break
            }
        case .openCode:
            guard let event = StrictJSON.parse(line.trimmed()) else { return }
            switch event["type"]?.stringValue {
            case "text"?:
                if let text = event.at("part", "text")?.stringValue { collector.append(text) }
            case "error"?:
                let message = event.at("error", "data", "message") ?? event.at("error", "message") ?? event["message"]
                done.resolve(.failure(EvaError(message?.stringValue ?? "OpenCode CLI error")))
            default: break
            }
        default:
            collector.append(line + "\n")
        }
    }
}

/// Direct BYOK HTTP client (OpenAI, Anthropic, Gemini REST APIs), without streaming or history.
public func runByokTurn(_ kind: ProviderKind, byok: ByokConfig, req: TurnRequest) async throws -> TurnResponse {
    let started = ContinuousClock.now
    let vendor = try ByokVendor(kind)
    let key = try vendor.requiredKey(byok)
    let base = vendor.base(byok)
    let prompt = JSONValue.string(req.prompt)
    let system = JSONValue.string(req.systemPrompt)
    let model = JSONValue.string(req.model)

    let url: String
    let body: JSONValue
    switch vendor {
    case .openAi:
        url = "\(base)/chat/completions"
        let images = req.images.map { img -> JSONValue in
            ["type": "image_url", "image_url": ["url": .string("data:\(img.mimeType);base64,\(img.base64Data)")]]
        }
        body = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": .array([["type": "text", "text": prompt]] + images)],
            ],
            "temperature": 0.1,
        ]
    case .anthropic:
        url = "\(base)/messages"
        let content = [["type": "text", "text": prompt]] + req.images.map(anthropicImage)
        // Thinking counts toward `max_tokens`, so the limit leaves room for it.
        var fields: [String: JSONValue] = [
            "model": model, "max_tokens": 4096, "system": system,
            "messages": [["role": "user", "content": .array(content)]],
        ]
        fields.merge(claudeTuning(model: req.model, effort: req.effort, showThinking: false)) { $1 }
        body = .object(fields)
    case .gemini:
        url = "\(base)/v1beta/models/\(req.model):generateContent"
        body = [
            "system_instruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": .array([["text": prompt]] + req.images.map(geminiImage))]],
            "generationConfig": ["temperature": 0.1],
        ]
    }
    let reply = try await HTTPClient(timeout: 60).send(url, headers: vendor.headers(key), body: body)
    try await ensureSuccess(reply, secret: key)
    let text = vendor.replyText(try await reply.json())
    return TurnResponse(rawText: text, thoughts: "", elapsedMs: started.elapsedMs)
}

func redactSecret(_ text: String, _ secret: String) -> String {
    let secret = secret.trimmed()
    return secret.utf8.count >= 4 ? text.replacingText(secret, with: "[REDACTED]") : text
}

/// Validates a BYOK API key & optional custom Base URL live, returning latency and model info.
public func testByokConnection(_ kind: ProviderKind, byok: ByokConfig, model: String) async throws -> String {
    let started = ContinuousClock.now
    guard let vendor = try? ByokVendor(kind) else { throw EvaError("API test is only for BYOK providers") }
    let key = vendor.key(byok)
    if key.isEmpty { throw EvaError("Enter \(vendor == .gemini ? "a" : "an") \(vendor.name) API key first") }

    func failure(_ reply: HTTPReply) async throws -> EvaError {
        let body = redactSecret(try await reply.text(), key)
        return EvaError("HTTP \(reply.status) · \(body.scalarPrefix(120))")
    }

    let http = HTTPClient(timeout: 15)
    let base = vendor.base(byok)
    let headers = vendor.headers(key)
    let url = vendor == .gemini ? "\(base)/v1beta/models" : "\(base)/models"
    let reply: HTTPReply
    do {
        reply = try await http.send(url, headers: headers)
    } catch {
        throw withContext("Failed to reach \(url)", error)
    }
    if reply.isSuccess {
        let list = try await attempt { try await reply.json() }
        let models = (try? list.get())?[vendor == .gemini ? "models" : "data"]?.arrayValue
        return "Connected · \(started.elapsedMs)ms (\(models?.count ?? 0) models visible)"
    }
    // Some OpenAI-compatible gateways disable GET /models; fallback to a 1-token ping
    if vendor == .openAi, reply.status == 404 || reply.status == 405 {
        let pingModel = model.isBlank ? "gpt-4.1-mini" : model.trimmed()
        let ping = try await http.send("\(base)/chat/completions", headers: headers, body: [
            "model": .string(pingModel), "max_tokens": 1, "messages": [["role": "user", "content": "ok"]],
        ])
        if ping.isSuccess { return "Connected · \(started.elapsedMs)ms (\(pingModel))" }
        throw try await failure(ping)
    }
    throw try await failure(reply)
}
