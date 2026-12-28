// Eva 3 Phase 4 cache-safe per-model prompt profiles and opt-in 1-turn stuck escalation.
//
// Keeps the shared system prompt prefix byte-for-byte identical across turns so Anthropic /
// OpenAI / Gemini prompt caches stay hot, while appending at most a concise (<= 220 token)
// family addendum tuned for cheap low-reasoning models (`GPT-6 Luna Low`, `Gemini Helium Low`,
// `Claude Haiku`, and local VLMs like `Qwen3-VL`).

import EvaCore

public enum ModelFamily: Equatable, Sendable {
    case gpt6LunaLow, geminiHeliumLow, claudeHaiku, localVlm, standard
}

public struct ModelPromptProfile: Equatable, Sendable {
    public var family: ModelFamily
    public var label: String
    public var preferSetOfMark: Bool
    public var addendum: String

    public static func forModel(_ provider: ProviderKind, model: String, effort: ReasoningEffort) -> ModelPromptProfile {
        let m = model.trimmed().asciiLowercased()
        let isLow = effort == .low
        func has(_ names: String...) -> Bool { names.contains { m.containsText($0) } }

        if has("luna") || ([.codex, .openAiByok].contains(provider) && isLow && has("mini", "nano", "gpt-6")) {
            return ModelPromptProfile(
                family: .gpt6LunaLow,
                label: "GPT-6 Luna Low",
                preferSetOfMark: true,
                addendum: "\n[PROFILE: GPT-6 LUNA LOW]\n- Prefer compact multi-step JSON batches for deterministic clicks/typing; attach optional `expect_text`/`expect_window` checks after risky clicks so failures stop immediately.\n- When asked to click, type, or operate an app on screen, ALWAYS emit the actual tool actions first — NEVER answer from mental math or claim done without executing the requested UI actions.\n- For visual fallbacks, pick numbered Set-of-Mark badges (`click {\"number\":7}`) or exact UIA IDs instead of estimating pixels.\n- Keep `thought` <= 12 words (or omit on trivial clicks/games).")
        }
        if has("helium") || ([.antigravity, .geminiByok].contains(provider) && isLow && has("flash")) {
            return ModelPromptProfile(
                family: .geminiHeliumLow,
                label: "Gemini Helium Low",
                preferSetOfMark: true,
                addendum: "\n[PROFILE: GEMINI HELIUM LOW]\n- Output strictly ONE raw JSON object with valid double-quoted keys (no markdown fences, no commentary).\n- Always read `LAYER: Dialog/Sheet/Menu` nodes FIRST before touching underlying window controls.\n- Never repeat a failed click ID; use Set-of-Mark badge numbers (`click {\"number\":N}`) or `screenshot {\"resolution\":\"360p\",\"som\":true}` if a control is missing.")
        }
        if has("haiku") || ([.claude, .anthropicByok].contains(provider) && isLow) {
            return ModelPromptProfile(
                family: .claudeHaiku,
                label: "Claude Haiku / Low",
                preferSetOfMark: true,
                addendum: "\n[PROFILE: CLAUDE HAIKU]\n- Keep plans crisp and batched; rely on live UIA IDs and Set-of-Mark badge numbers rather than coordinate math.\n- Stop and report truthfully if a control is missing or protected.")
        }
        if has("qwen", "llava", "internvl", "local", "ollama") {
            return ModelPromptProfile(
                family: .localVlm,
                label: "Local VLM",
                preferSetOfMark: true,
                addendum: "\n[PROFILE: LOCAL VLM]\n- Emit ONE short JSON action object only. Prefer UIA `id` or Set-of-Mark `number` (`{\"tool\":\"click\",\"args\":{\"number\":3}}`) over raw x/y guesses.")
        }
        return ModelPromptProfile(family: .standard, label: "Standard", preferSetOfMark: false, addendum: "")
    }

    /// Appends the model-specific addendum strictly AFTER the shared `basePrompt` so
    /// prefix-based KV/prompt caches remain 100% intact.
    public func buildSystemPrompt(_ basePrompt: String) -> String { basePrompt + addendum }
}

/// Tracks consecutive stuck turns (`stale_target`, parse error, or repeated no-progress action)
/// and triggers **exactly one** recovery turn on `stuckEscalationModel` before returning
/// immediately to the cheap default model (EVA3 §3.4).
public struct EscalationTracker: Sendable {
    private var consecutiveStuck = 0
    private var escalatedTurnsUsed = 0
    private var escalateNext = false
    private let maxEscalationsPerRun: Int

    public init(maxEscalationsPerRun: Int = 0) { self.maxEscalationsPerRun = maxEscalationsPerRun }

    /// Record a failed / stale / repeated no-progress turn. After 2 consecutive stuck turns
    /// (and if an escalation model is configured), arms a single recovery escalation turn.
    @discardableResult
    public mutating func recordStuck(_ escalationModel: String) -> Bool {
        consecutiveStuck += 1
        guard !escalationModel.trimmed().isEmpty, consecutiveStuck >= 2, escalatedTurnsUsed < maxEscalationsPerRun
        else { return false }
        escalateNext = true
        return true
    }

    /// Record real forward progress, resetting the stuck streak immediately.
    public mutating func recordProgress() {
        consecutiveStuck = 0
        escalateNext = false
    }

    /// Resolves the model ID to use for the upcoming turn. If an escalation turn is armed,
    /// consumes it immediately so the *following* turn drops right back to `baseModel`.
    public mutating func selectTurnModel(
        _ baseModel: String, escalationModel: String
    ) -> (model: String, escalated: Bool) {
        let escalation = escalationModel.trimmed()
        guard escalateNext, !escalation.isEmpty, !escalation.equalsIgnoringASCIICase(baseModel.trimmed())
        else { return (baseModel, false) }
        escalateNext = false
        consecutiveStuck = 0
        escalatedTurnsUsed += 1
        return (escalation, true)
    }
}
