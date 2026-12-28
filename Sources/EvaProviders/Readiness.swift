import EvaCore
import Foundation

/// Scoped readiness identity bound to provider, account, endpoint/credentials fingerprint,
/// model, reasoning effort, and live connection generation (EVA2.md §1).
public struct ReadinessKey: Hashable, Sendable {
    public var provider: ProviderKind
    public var accountId: UUID?
    public var endpointFingerprint: UInt64
    public var model: String
    public var effort: ReasoningEffort
    public var connectionGeneration: UInt64

    public init(
        provider: ProviderKind, accountId: UUID?, byok: ByokConfig, model: String, effort: ReasoningEffort,
        connectionGeneration: UInt64
    ) {
        self.provider = provider
        self.accountId = accountId
        endpointFingerprint = Self.fingerprint(provider, byok)
        self.model = model.trimmed()
        self.effort = effort
        self.connectionGeneration = connectionGeneration
    }

    /// Computes a non-reversible fingerprint of the configured endpoint & credential state
    /// so changing an API key or base URL immediately invalidates cached readiness without
    /// ever storing secrets in the cache key. Only valid while this process runs.
    private static func fingerprint(_ kind: ProviderKind, _ byok: ByokConfig) -> UInt64 {
        var h = Hasher()
        h.combine(kind)
        switch kind {
        case .openAiByok:
            h.combine(byok.openaiBaseUrl.trimmed())
            h.combine(byok.openaiApiKey.trimmed())
        case .anthropicByok:
            h.combine(byok.anthropicBaseUrl.trimmed())
            h.combine(byok.anthropicApiKey.trimmed())
        case .geminiByok:
            h.combine(byok.geminiBaseUrl.trimmed())
            h.combine(byok.geminiApiKey.trimmed())
        default: break
        }
        return UInt64(bitPattern: Int64(h.finalize()))
    }
}

/// Short-TTL scoped readiness cache with single-flight coalescing.
///
/// Guarantees:
/// - Installed CLI or model list alone NEVER marks readiness.
/// - Concurrent readiness checks for the same `ReadinessKey` coalesce into ONE probe.
/// - Valid session turns refresh the TTL automatically so subsequent local commands dispatch in <15ms.
/// - Logout, disconnect, quota, auth failure, model rejection, or settings change invalidate immediately.
public final class ReadinessCache: Sendable {
    private struct Entry {
        var verifiedAt: ContinuousClock.Instant
        var latencyMs: UInt64
    }
    private let entries = Locked<[ReadinessKey: Entry]>([:])
    private let inflight = Locked<[ReadinessKey: Promise<UInt64>]>([:])

    public init() {}

    /// Returns cached verification latency if `key` is still fresh within `ttl`.
    public func freshReady(_ key: ReadinessKey, ttl: Duration) -> UInt64? {
        entries.with { entries in
            guard let entry = entries[key] else { return nil }
            if ContinuousClock.now - entry.verifiedAt <= ttl { return entry.latencyMs }
            entries.removeValue(forKey: key)
            return nil
        }
    }

    /// Records or refreshes a verified readiness acknowledgement for `key`.
    public func markReady(_ key: ReadinessKey, latencyMs: UInt64) {
        entries.with { $0[key] = Entry(verifiedAt: .now, latencyMs: latencyMs) }
    }

    /// Invalidates a specific readiness key (e.g. on rejected model or settings change).
    public func invalidateKey(_ key: ReadinessKey) {
        entries.with { _ = $0.removeValue(forKey: key) }
    }

    /// Invalidates every cached readiness entry for `(provider, accountId)`.
    public func invalidateAccount(_ provider: ProviderKind, accountId: UUID?) {
        entries.with { $0 = $0.filter { !($0.key.provider == provider && $0.key.accountId == accountId) } }
    }

    /// Clears all cached readiness entries.
    public func clear() { entries.with { $0.removeAll() } }

    /// Runs `probe` once for concurrent callers sharing `key` and caches successful verification.
    /// `cached` is true when another check answered.
    public func checkCoalesced(
        _ key: ReadinessKey, ttl: Duration, probe: @Sendable () async throws -> UInt64
    ) async throws -> (latencyMs: UInt64, cached: Bool) {
        if freshReady(key, ttl: ttl) != nil { return (0, true) }

        // Either join an existing in-flight probe for the exact same key or become the leader.
        let (promise, isLeader) = inflight.with { inflight -> (Promise<UInt64>, Bool) in
            if let existing = inflight[key] { return (existing, false) }
            let new = Promise<UInt64>()
            inflight[key] = new
            return (new, true)
        }
        guard isLeader else { return (try await promise.value(), true) }

        let finish = { @Sendable (result: Result<UInt64, Error>) in
            self.inflight.with { if $0[key] === promise { $0.removeValue(forKey: key) } }
            promise.resolve(result)
        }
        // Only matters when this task is cancelled: followers must not wait for nothing.
        defer { finish(.failure(EvaError("Readiness probe cancelled."))) }
        let result = try await attempt(probe)
        switch result {
        case .success(let ms): markReady(key, latencyMs: ms)
        case .failure: invalidateKey(key)
        }
        finish(result)
        return (try result.get(), false)
    }
}
