import EvaCore
import Foundation
import Testing
@testable import EvaProviders

@Suite struct ReadinessTests {
    private func key(generation: UInt64) -> ReadinessKey {
        ReadinessKey(
            provider: .antigravity, accountId: nil, byok: ByokConfig(), model: "gemini-helium", effort: .low,
            connectionGeneration: generation)
    }

    @Test func coalescesConcurrentReadinessChecksAndRespectsInvalidation() async throws {
        let cache = ReadinessCache()
        let key = key(generation: 1)
        let calls = Locked(0)

        async let t1 = cache.checkCoalesced(key, ttl: .seconds(60)) {
            calls.with { $0 += 1 }
            try await Task.sleep(for: .milliseconds(40))
            return 42
        }
        async let t2 = {
            try await Task.sleep(for: .milliseconds(8))
            return try await cache.checkCoalesced(key, ttl: .seconds(60)) {
                calls.with { $0 += 1 }
                return 99
            }
        }()
        let (r1, r2) = try await (t1, t2)
        #expect(r1 == (42, false))
        #expect(r2 == (42, true))
        #expect(calls.with { $0 } == 1, "concurrent checks must coalesce")

        // Subsequent check hits cache immediately
        let r3 = try await cache.checkCoalesced(key, ttl: .seconds(60)) {
            calls.with { $0 += 1 }
            return 100
        }
        #expect(r3 == (0, true))
        #expect(calls.with { $0 } == 1)

        // Changing model, effort, connection generation, or API key misses cache
        #expect(cache.freshReady(self.key(generation: 2), ttl: .seconds(60)) == nil)

        // Account invalidation clears cached readiness immediately
        cache.invalidateAccount(.antigravity, accountId: nil)
        #expect(cache.freshReady(key, ttl: .seconds(60)) == nil)
    }

    @Test func failedProbeIsNeverCachedAsReady() async {
        let cache = ReadinessCache()
        var byok = ByokConfig()
        byok.openaiApiKey = "bad"
        let key = ReadinessKey(
            provider: .openAiByok, accountId: nil, byok: byok, model: "gpt-5.4-mini", effort: .low,
            connectionGeneration: 0)
        await #expect(throws: EvaError("invalid api key")) {
            try await cache.checkCoalesced(key, ttl: .seconds(60)) { throw EvaError("invalid api key") }
        }
        #expect(cache.freshReady(key, ttl: .seconds(60)) == nil)
    }
    @Test func aCancelledProbeReleasesThoseWaitingForIt() async throws {
        let cache = ReadinessCache()
        let key = key(generation: 1)
        let started = Promise<Void>()
        let leader = Task {
            try await cache.checkCoalesced(key, ttl: .seconds(60)) {
                started.resolve(.success(()))
                try await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        try await started.value()
        let follower = Task { try await cache.checkCoalesced(key, ttl: .seconds(60)) { 2 } }
        try await Task.sleep(for: .milliseconds(50))
        leader.cancel()
        await #expect(throws: CancellationError.self) { try await leader.value }
        await #expect(throws: EvaError("Readiness probe cancelled.")) { try await follower.value }
        #expect(try await cache.checkCoalesced(key, ttl: .seconds(60)) { 3 } == (3, false))
    }
}
