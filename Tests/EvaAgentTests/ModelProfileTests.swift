import EvaCore
import Testing
@testable import EvaAgent

@Suite struct ModelProfileTests {
    @Test func preservesSharedPromptPrefixForPromptCaching() {
        let base = "BASE SYSTEM PROMPT"
        let cases: [(ProviderKind, String, ReasoningEffort, ModelFamily)] = [
            (.codex, "gpt-6-luna", .low, .gpt6LunaLow),
            (.antigravity, "gemini-helium", .low, .geminiHeliumLow),
            (.claude, "claude-haiku-5-5", .low, .claudeHaiku),
            (.openAiByok, "qwen3-vl-8b", .low, .localVlm),
            (.codex, "gpt-6-pro", .high, .standard),
        ]
        for (provider, model, effort, family) in cases {
            let profile = ModelPromptProfile.forModel(provider, model: model, effort: effort)
            #expect(profile.family == family)
            #expect(profile.buildSystemPrompt(base).startsWith(base), "cache prefix must stay byte-identical")
            #expect(profile.addendum.utf8.count < 700, "addendum must stay compact")
        }
    }

    @Test func escalatesForSingleRecoveryTurnThenReturnsToCheapModel() {
        var tracker = EscalationTracker(maxEscalationsPerRun: 2)
        func next() -> (String, Bool) { tracker.selectTurnModel("gemini-helium", escalationModel: "gemini-neon") }
        func stuck() -> Bool { tracker.recordStuck("gemini-neon") }
        #expect(next() == ("gemini-helium", false))
        #expect(!stuck())
        #expect(stuck())
        // Next turn escalates ONCE
        #expect(next() == ("gemini-neon", true))
        // Immediately returns to cheap model on following turn!
        #expect(next() == ("gemini-helium", false))
        // Progress resets streak cleanly
        tracker.recordStuck("gemini-neon")
        tracker.recordProgress()
        #expect(!stuck())
    }
}
