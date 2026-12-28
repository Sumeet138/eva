import EvaCore
import Foundation
import Testing
@testable import EvaProviders

@Suite struct EngineTests {
    @Test func exposesCliStartupLabelsAndNotifications() {
        #expect(ProviderEngine.cliStartupLabel(.antigravity) == "Starting agy acp…")
        #expect(ProviderEngine.cliStartupLabel(.codex) == "Starting Codex CLI…")
        #expect(ProviderEngine.cliStartupLabel(.claude) == "Starting Claude CLI…")
        #expect(ProviderEngine.cliStartupLabel(.openAiByok) == nil)

        let engine = ProviderEngine()
        let scoped = engine.forAccount(UUID())
        let wakes = Locked(0)
        engine.setStartupNotify { wakes.with { $0 += 1 } }
        #expect(engine.startupStatus() == nil)

        var g1: ProviderEngine.StartupStatusGuard? = scoped.beginStartupStatus(.antigravity, "Starting agy acp…")
        var g2: ProviderEngine.StartupStatusGuard? = scoped.beginStartupStatus(.codex, "Starting Codex CLI…")
        withExtendedLifetime((g1, g2)) {
            #expect(engine.startupStatus(for: .antigravity) == "Starting agy acp…")
            #expect(engine.startupStatus(for: .codex) == "Starting Codex CLI…")
        }
        // Dropping g1 BEFORE g2 (out-of-order concurrent completion) must NEVER leak g1 back!
        g1 = nil
        withExtendedLifetime(g2) {
            #expect(engine.startupStatus(for: .antigravity) == nil)
            #expect(engine.startupStatus(for: .codex) == "Starting Codex CLI…")
        }
        g2 = nil
        #expect(engine.startupStatus() == nil)
        #expect(engine.startupStatus(for: .antigravity) == nil)
        #expect(engine.startupStatus(for: .codex) == nil)
        #expect(wakes.with { $0 } == 4)
    }
    @Test func readinessUsesTheProviderReplyAndGeneration() async throws {
        let server = try MockHTTP([
            MockHTTP.ok("application/json", #"{"choices":[{"message":{"content":"{\"done\":\"READY\"}"}}]}"#),
            MockHTTP.ok("application/json", #"{"choices":[{"message":{"content":"no quota"}}]}"#),
        ])
        var byok = ByokConfig()
        byok.openaiApiKey = "k"
        byok.openaiBaseUrl = server.base
        let engine = ProviderEngine()
        func check() async throws -> Bool {
            try await engine.ensureReady(.openAiByok, byok: byok, model: "m", effort: .low, ttl: .seconds(60)) {
                $0.containsText("READY")
            }.cached
        }
        #expect(try await check() == false)
        #expect(try await check() == true)
        await engine.disconnect(.openAiByok)
        #expect(engine.connectionGeneration(.openAiByok) == 1)
        await #expect(throws: EvaError("no quota")) { try await check() }
        #expect(!engine.isReadyCached(.openAiByok, byok: byok, model: "m", effort: .low, ttl: .seconds(60)))
    }
}
