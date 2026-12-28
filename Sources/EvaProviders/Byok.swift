import EvaCore
import Foundation

private let maxByokHistoryTurns = 10
private let maxErrorBodyBytes = 8192
private let maxErrorSnippetChars = 320

/// A provider API used with the user's own key.
enum ByokVendor: Sendable {
    case openAi, anthropic, gemini

    init(_ kind: ProviderKind) throws {
        switch kind {
        case .openAiByok: self = .openAi
        case .anthropicByok: self = .anthropic
        case .geminiByok: self = .gemini
        default: throw EvaError("not a BYOK provider")
        }
    }

    var name: String {
        switch self {
        case .openAi: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Gemini"
        }
    }

    func key(_ byok: ByokConfig) -> String {
        switch self {
        case .openAi: byok.openaiApiKey.trimmed()
        case .anthropic: byok.anthropicApiKey.trimmed()
        case .gemini: byok.geminiApiKey.trimmed()
        }
    }

    func requiredKey(_ byok: ByokConfig) throws -> String {
        let key = key(byok)
        if key.isEmpty { throw EvaError("\(name) API key is empty — set it in Settings") }
        return key
    }

    /// The configured or default base URL. For Anthropic it includes `/v1`.
    func base(_ byok: ByokConfig) -> String {
        let (custom, standard) = switch self {
        case .openAi: (byok.openaiBaseUrl, "https://api.openai.com/v1")
        case .anthropic: (byok.anthropicBaseUrl, "https://api.anthropic.com")
        case .gemini: (byok.geminiBaseUrl, "https://generativelanguage.googleapis.com")
        }
        let base = custom.isBlank ? standard : custom.trimmingEndSlashes
        return self == .anthropic && !base.endsWith("/v1") ? base + "/v1" : base
    }

    /// Errors include the URL, so the key must not be part of it.
    func headers(_ key: String) -> [String: String] {
        switch self {
        case .openAi: ["authorization": "Bearer \(key)"]
        case .anthropic: ["x-api-key": key, "anthropic-version": "2023-06-01"]
        case .gemini: ["x-goog-api-key": key]
        }
    }

    /// The text of a reply that is not streamed.
    func replyText(_ reply: JSONValue) -> String {
        switch self {
        case .openAi:
            return reply.at("choices", "0", "message", "content")?.stringValue ?? ""
        case .anthropic:
            // A Claude reply can begin with thinking blocks, so take the text blocks by type.
            return (reply["content"]?.arrayValue ?? [])
                .filter { $0["type"]?.stringValue == "text" }
                .compactMap { $0["text"]?.stringValue }
                .joined()
        case .gemini:
            return reply.at("candidates", "0", "content", "parts", "0", "text")?.stringValue ?? ""
        }
    }
}

/// Persistent HTTP/2 keep-alive BYOK client with multi-turn session history, Anthropic prompt
/// caching, live SSE streaming, effort forwarding, and instant cancellation across OpenAI,
/// Anthropic, and Gemini REST APIs.
public final class WarmByokClient: Sendable {
    private struct Turn {
        var user: String
        var assistant: String
    }

    private struct Session {
        var model = ""
        var systemPrompt = ""
        /// Prior images are omitted to keep payloads fast while preserving full step memory
        /// and prompt prefix KV-cache.
        var turns: [Turn] = []
    }

    private let http = HTTPClient(timeout: 60, connectTimeout: .seconds(10))
    private let sessions = Locked<[ProviderKind: Session]>([:])
    private let cancelled = Notify()

    public init() {}

    public func cancelInflight() { cancelled.notifyWaiters() }

    public func resetSession(_ kind: ProviderKind) { sessions.with { _ = $0.removeValue(forKey: kind) } }

    /// Runs a stateless sidecar prompt over the existing HTTP/2 pool (used for background
    /// pre-compaction without touching the active session's history or cancel signal).
    public func runSidecarPrompt(
        _ kind: ProviderKind, byok: ByokConfig, model: String, effort: ReasoningEffort, systemPrompt: String,
        prompt: String
    ) async throws -> String {
        let req = TurnRequest(systemPrompt: systemPrompt, prompt: prompt, model: model, effort: effort, newSession: true)
        return try await send(ByokVendor(kind), byok, req, history: [], onDelta: nil).text.trimmed()
    }

    public func sendTurn(
        _ kind: ProviderKind, byok: ByokConfig, req: TurnRequest, onDelta: DeltaSink? = nil
    ) async throws -> TurnResponse {
        let started = ContinuousClock.now
        let vendor = try ByokVendor(kind)
        let history = sessions.with { sessions -> [Turn] in
            let current = sessions[kind]
            if let current, !req.newSession, current.model == req.model, current.systemPrompt == req.systemPrompt {
                return current.turns
            }
            sessions[kind] = Session(model: req.model, systemPrompt: req.systemPrompt)
            return []
        }

        let cancel = cancelled.notified()
        let (text, thoughts) = try await withThrowingTaskGroup(of: (text: String, thoughts: String).self) { group in
            defer { group.cancelAll() }
            group.addTask { try await self.send(vendor, byok, req, history: history, onDelta: onDelta) }
            group.addTask {
                try await cancel.value()
                throw EvaError("BYOK request cancelled")
            }
            return try await group.next()!
        }

        // Persist compact multi-turn record for KV-cache & action memory on subsequent steps
        if !text.isBlank {
            let user = req.images.isEmpty
                ? req.prompt : "[\(req.images.count) screenshot(s) attached]\n\(req.prompt)"
            sessions.with { sessions in
                var session = sessions[kind] ?? Session()
                session.turns = (session.turns + [Turn(user: user, assistant: text)]).suffix(maxByokHistoryTurns)
                sessions[kind] = session
            }
        }
        return TurnResponse(rawText: text, thoughts: thoughts, elapsedMs: started.elapsedMs)
    }

    private func send(
        _ vendor: ByokVendor, _ byok: ByokConfig, _ req: TurnRequest, history: [Turn], onDelta: DeltaSink?
    ) async throws -> (text: String, thoughts: String) {
        let key = try vendor.requiredKey(byok)
        let base = vendor.base(byok)
        let (url, body) = switch vendor {
        case .openAi: ("\(base)/chat/completions", Self.openAiBody(req, history))
        case .anthropic: ("\(base)/messages", Self.anthropicBody(req, history))
        case .gemini:
            ("\(base)/v1beta/models/\(req.model):streamGenerateContent?alt=sse", Self.geminiBody(req, history))
        }
        let reply = try await http.send(url, headers: vendor.headers(key), body: body)
        try await ensureSuccess(reply, secret: key)
        return try await readSseOrJson(reply, vendor, onDelta)
    }

    private static func openAiBody(_ req: TurnRequest, _ history: [Turn]) -> JSONValue {
        func message(_ role: String, _ content: JSONValue) -> JSONValue { ["role": .string(role), "content": content] }
        var messages: [JSONValue] = []
        if !req.systemPrompt.isEmpty { messages.append(message("system", .string(req.systemPrompt))) }
        for turn in history {
            messages.append(message("user", .string(turn.user)))
            messages.append(message("assistant", .string(turn.assistant)))
        }
        if req.images.isEmpty {
            messages.append(message("user", .string(req.prompt)))
        } else {
            let images = req.images.map { img -> JSONValue in
                ["type": "image_url", "image_url": [
                    "url": .string("data:\(img.mimeType);base64,\(img.base64Data)"),
                    "detail": img.base64Data.utf8.count <= 24_000 ? "low" : "auto",
                ]]
            }
            messages.append(message("user", .array([["type": "text", "text": .string(req.prompt)]] + images)))
        }
        var body: [String: JSONValue] = ["model": .string(req.model), "messages": .array(messages), "stream": true]
        if isOpenAiReasoningModel(req.model) {
            body["reasoning_effort"] = .string(req.effort.asStr)
        } else {
            body["temperature"] = 0.1
        }
        return .object(body)
    }

    private static func anthropicBody(_ req: TurnRequest, _ history: [Turn]) -> JSONValue {
        var messages: [JSONValue] = []
        for (index, turn) in history.enumerated() {
            messages.append(["role": "user", "content": .string(turn.user)])
            // A cache breakpoint on the newest earlier reply lets each turn reuse everything
            // before it. History only grows within a session, so the prefix stays the same.
            var block: [String: JSONValue] = ["type": "text", "text": .string(turn.assistant)]
            if index == history.count - 1 { block["cache_control"] = ["type": "ephemeral"] }
            messages.append(["role": "assistant", "content": [.object(block)]])
        }
        let content = req.images.map(anthropicImage) + [["type": "text", "text": .string(req.prompt)]]
        messages.append(["role": "user", "content": .array(content)])
        // Thinking counts toward `max_tokens`, so the limit leaves room for it before the plan.
        var body: [String: JSONValue] = [
            "model": .string(req.model), "max_tokens": 16000, "stream": true, "messages": .array(messages),
        ]
        body.merge(claudeTuning(model: req.model, effort: req.effort, showThinking: true)) { $1 }
        // Mark system prompt with Anthropic ephemeral prompt caching for ~90% TTFT/token savings!
        if !req.systemPrompt.isEmpty {
            body["system"] = [
                ["type": "text", "text": .string(req.systemPrompt), "cache_control": ["type": "ephemeral"]],
            ]
        }
        return .object(body)
    }

    private static func geminiBody(_ req: TurnRequest, _ history: [Turn]) -> JSONValue {
        var contents: [JSONValue] = []
        for turn in history {
            contents.append(["role": "user", "parts": [["text": .string(turn.user)]]])
            contents.append(["role": "model", "parts": [["text": .string(turn.assistant)]]])
        }
        let parts = req.images.map(geminiImage) + [["text": .string(req.prompt)]]
        contents.append(["role": "user", "parts": .array(parts)])
        var config: [String: JSONValue] = ["temperature": 0.1]
        if let budget = geminiThinkingBudget(req.model, req.effort) {
            config["thinkingConfig"] = ["thinkingBudget": .int(budget)]
        }
        var body: [String: JSONValue] = ["contents": .array(contents), "generationConfig": .object(config)]
        if !req.systemPrompt.isEmpty {
            body["system_instruction"] = ["parts": [["text": .string(req.systemPrompt)]]]
        }
        return .object(body)
    }
}

/// Also the image block of Claude Code's stream-json input.
func anthropicImage(_ img: ChatImage) -> JSONValue {
    ["type": "image", "source": [
        "type": "base64", "media_type": .string(img.mimeType), "data": .string(img.base64Data),
    ]]
}

func geminiImage(_ img: ChatImage) -> JSONValue {
    ["inline_data": ["mime_type": .string(img.mimeType), "data": .string(img.base64Data)]]
}

/// Checks an HTTP response status without discarding the provider's error body,
/// and redacts the request secret if a gateway ever echoes it back.
func ensureSuccess(_ reply: HTTPReply, secret: String) async throws {
    if reply.isSuccess { return }
    var detail = extractErrorDetail(try await reply.text(limit: maxErrorBodyBytes))
    detail = detail.replacingText(secret, with: "[REDACTED]")
    let status = "HTTP \(reply.status) \(canonicalReason(reply.status))"
    throw EvaError(detail.isEmpty ? status : "\(status): \(detail)")
}

private func extractErrorDetail(_ body: String) -> String {
    let trimmed = body.trimmed()
    if let value = StrictJSON.parse(trimmed) {
        // Gemini streaming endpoints may wrap errors in a 1-element JSON array: `[{"error": {...}}]`.
        let root = value[0] ?? value
        if let error = root["error"], error.objectValue != nil {
            var parts: [String] = []
            for field in ["code", "type", "status", "message"] {
                if let s = error[field]?.stringValue?.trimmed(), !s.isEmpty,
                   !parts.contains(where: { $0.equalsIgnoringASCIICase(s) }) {
                    parts.append(s)
                }
            }
            if !parts.isEmpty { return truncateSnippet(parts.joined(separator: ": ")) }
        }
        for key in ["error", "message", "detail"] {
            if let s = root[key]?.stringValue?.trimmed(), !s.isEmpty { return truncateSnippet(s) }
        }
    }
    return truncateSnippet(trimmed.splitWhitespace().joined(separator: " "))
}

private func truncateSnippet(_ s: String) -> String {
    s.scalarCount > maxErrorSnippetChars ? s.scalarPrefix(maxErrorSnippetChars) + "…" : s
}

private func readSseOrJson(
    _ reply: HTTPReply, _ vendor: ByokVendor, _ onDelta: DeltaSink?
) async throws -> (text: String, thoughts: String) {
    guard reply.contentType.asciiLowercased().containsText("text/event-stream") else {
        return (vendor.replyText(try await reply.json()), "")
    }
    let collector = TurnCollector(onDelta)
    let ending = Locked(ClaudeStreamEnding())
    try await reply.forEachLine { line in
        guard let data = line.trimmed().strippingPrefix("data:")?.trimmed(), !data.isEmpty, data != "[DONE]",
              let event = StrictJSON.parse(data) else { return }
        if vendor == .anthropic { ending.with { $0.note(event) } }
        for delta in sseDeltas(event, vendor) { collector.push(delta) }
    }
    let result = collector.finish()
    if let problem = ending.with({ $0.problem(text: result.text) }) { throw EvaError(problem) }
    return result
}

/// How a Claude stream ended, for the endings that are not a normal reply.
struct ClaudeStreamEnding {
    private var stopReason: String?
    private var refusal: String?
    private var error: String?

    mutating func note(_ event: JSONValue) {
        switch event["type"]?.stringValue {
        case "message_delta"?:
            if let reason = event.at("delta", "stop_reason")?.stringValue { stopReason = reason }
            let details = event.at("delta", "stop_details") ?? event["stop_details"]
            if let text = details?["explanation"]?.stringValue?.trimmed(), !text.isEmpty { refusal = text }
        case "error"?:
            let kind = event.at("error", "type")?.stringValue ?? "error"
            let message = event.at("error", "message")?.stringValue ?? ""
            error = message.isEmpty ? kind : "\(kind): \(message)"
        default:
            break
        }
    }

    /// What to tell the user, or nil when the reply is usable as it is.
    func problem(text: String) -> String? {
        if let error { return "Claude stopped mid-reply (\(error))" }
        switch stopReason {
        case "refusal"?:
            return "Claude declined this request" + (refusal.map { ": \($0)" } ?? ".")
        case "max_tokens"? where text.isBlank:
            return "Claude used its whole reply allowance on thinking before it answered. Lower the effort setting and try again."
        default:
            return nil
        }
    }
}

/// The request fields that newer Claude models take beyond the basics: adaptive thinking
/// and an effort level. Older models reject both, so they, and unknown model names behind a
/// custom base URL, get nothing extra.
func claudeTuning(model: String, effort: ReasoningEffort, showThinking: Bool) -> [String: JSONValue] {
    let name = model.trimmed().asciiLowercased()
    func named(_ parts: String...) -> Bool { parts.contains { name.containsText($0) } }
    let from46 = named("claude-opus-4-6", "claude-sonnet-4-6")
    let newer = named(
        "claude-fable", "claude-mythos", "claude-opus-5", "claude-sonnet-5", "claude-haiku-5",
        "claude-opus-4-7", "claude-opus-4-8")
    guard from46 || newer else { return [:] }
    // `xhigh` arrived after the 4.6 models.
    let level = effort == .xhigh && !newer ? "high" : effort.asStr
    // Newer models hide their thinking unless asked for a summary. Thinking is billed the
    // same either way; the summary only lets the notch show what the model is considering.
    let thinking: JSONValue = newer && showThinking
        ? ["type": "adaptive", "display": "summarized"] : ["type": "adaptive"]
    return ["output_config": ["effort": .string(level)], "thinking": thinking]
}

private func sseDeltas(_ event: JSONValue, _ vendor: ByokVendor) -> [TurnDelta] {
    var out: [TurnDelta] = []
    func add(_ value: JSONValue?, _ delta: (String) -> TurnDelta) {
        if let text = value?.stringValue, !text.isEmpty { out.append(delta(text)) }
    }
    switch vendor {
    case .openAi:
        let delta = event.at("choices", "0", "delta")
        add(delta?["reasoning_content"] ?? delta?["reasoning"], TurnDelta.thought)
        add(delta?["content"], TurnDelta.text)
    case .anthropic:
        guard event["type"]?.stringValue == "content_block_delta", let delta = event["delta"] else { break }
        switch delta["type"]?.stringValue {
        case "thinking_delta"?: add(delta["thinking"], TurnDelta.thought)
        case "text_delta"?: add(delta["text"], TurnDelta.text)
        default: break
        }
    case .gemini:
        for part in event.at("candidates", "0", "content", "parts")?.arrayValue ?? [] {
            add(part["text"], part["thought"]?.boolValue == true ? TurnDelta.thought : TurnDelta.text)
        }
    }
    return out
}

private func isOpenAiReasoningModel(_ model: String) -> Bool {
    let m = model.trimmed().asciiLowercased()
    return ["o1", "o3", "o4", "gpt-5", "gpt-6"].contains { m.startsWith($0) }
}

private func geminiThinkingBudget(_ model: String, _ effort: ReasoningEffort) -> Int64? {
    let m = model.trimmed().asciiLowercased()
    guard ["2.5", "gemini-3", "gemini-4"].contains(where: { m.containsText($0) }) else { return nil }
    switch effort {
    case .low: return m.containsText("flash") || m.containsText("lite") ? 0 : 256
    case .medium: return 1024
    case .high: return 4096
    case .xhigh: return 8192
    }
}
