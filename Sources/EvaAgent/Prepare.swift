// Concurrent session preparation (EVA2.md §1 / Skydive-Neo).
//
// Overlaps foreground UIA snapshot capture, scoped provider readiness verification, and
// lightweight network health checking the moment activation or filler speech begins —
// skipping work that is already fresh and cancelling cleanly on Stop.

import EvaAccessibility
import EvaCore
import EvaProviders
import Foundation

private let snapshotFresh = Duration.milliseconds(350)

public struct PreparedContext: Sendable {
    public typealias Readiness = Result<(latencyMs: UInt64, cached: Bool), EvaError>

    public var snapshot: UiSnapshot?
    public var readiness: Readiness
    public var network: NetworkSnapshot
    public var preparedMs: UInt64
    public var capturedAt: ContinuousClock.Instant

    public init(
        snapshot: UiSnapshot?, readiness: Readiness, network: NetworkSnapshot, preparedMs: UInt64,
        capturedAt: ContinuousClock.Instant = .now
    ) {
        self.snapshot = snapshot
        self.readiness = readiness
        self.network = network
        self.preparedMs = preparedMs
        self.capturedAt = capturedAt
    }
}

/// Share one instance.
public final class SessionPreparer: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: (at: ContinuousClock.Instant, snapshot: UiSnapshot)?

    public init() {}

    /// Returns a cached foreground snapshot if younger than `maxAge`, avoiding redundant UIA walks.
    public func freshSnapshot(maxAge: Duration) -> UiSnapshot? {
        lock.withLock {
            guard let cached, ContinuousClock.now - cached.at <= maxAge else { return nil }
            return cached.snapshot
        }
    }

    public func storeSnapshot(_ snap: UiSnapshot) { lock.withLock { cached = (.now, snap) } }

    public func invalidateSnapshot() { lock.withLock { cached = nil } }

    /// Runs foreground UIA capture, coalesced provider readiness check, and network probe
    /// concurrently, cancelling immediately if `hub` fires Stop.
    public func prepareConcurrent(
        uia: UiaEngine, providers: ProviderEngine, cfg: AppConfig, hub: SteeringHub, skipSnapshot: Bool,
        validateReply: @escaping @Sendable (String) -> Bool
    ) async -> PreparedContext {
        let started = ContinuousClock.now
        func elapsedMs() -> UInt64 { UInt64(max(0, (ContinuousClock.now - started) / .milliseconds(1))) }

        let work = await runUnlessCancelled(hub) { [self] in
            async let snapshot = captureSnapshot(uia, cfg, skip: skipSnapshot)
            async let readiness = checkReadiness(providers, cfg, validateReply)
            async let network = cfg.networkHealthMonitoring
                ? providers.networkMonitor.probe(force: false) : providers.networkMonitor.snapshot()
            return await (snapshot, readiness, network)
        }
        guard let (snapshot, readiness, network) = work else {
            return PreparedContext(
                snapshot: nil, readiness: .failure(EvaError("Cancelled by user.")),
                network: providers.networkMonitor.snapshot(), preparedMs: elapsedMs())
        }
        return PreparedContext(snapshot: snapshot, readiness: readiness, network: network, preparedMs: elapsedMs())
    }

    private func captureSnapshot(_ uia: UiaEngine, _ cfg: AppConfig, skip: Bool) async -> UiSnapshot? {
        if skip { return nil }
        if let fresh = freshSnapshot(maxAge: snapshotFresh) { return fresh.withholding(cfg.excludedApps) }
        guard let snap = try? await uia.snapshotForeground(maxNodes: 90).withholding(cfg.excludedApps), !Task.isCancelled
        else { return nil }
        storeSnapshot(snap)
        return snap
    }

    private func checkReadiness(
        _ providers: ProviderEngine, _ cfg: AppConfig, _ validateReply: @escaping @Sendable (String) -> Bool
    ) async -> PreparedContext.Readiness {
        do {
            return .success(
                try await providers.ensureReady(
                    cfg.provider, byok: cfg.api(), model: cfg.model, effort: cfg.reasoningEffort,
                    ttl: .seconds(max(cfg.readinessTtlSecs, 15)), validateReply: validateReply))
        } catch {
            return .failure((error as? EvaError) ?? EvaError(error.localizedDescription))
        }
    }
}

/// Races `hub.cancelled()` against `work`. Returns `nil` as soon as Stop fires or the calling
/// task is cancelled, without waiting for `work` to notice that it was cancelled. `work` does not start when
/// Stop was already requested.
func runUnlessCancelled<T: Sendable>(_ hub: SteeringHub, _ work: @escaping @Sendable () async -> T) async -> T? {
    if hub.isCancelled || Task.isCancelled { return nil }
    let (results, continuation) = AsyncStream.makeStream(of: T?.self, bufferingPolicy: .bufferingOldest(1))
    let worker = Task { continuation.yield(await work()) }
    let stop = Task {
        await hub.cancelled()
        continuation.yield(nil)
    }
    defer {
        worker.cancel()
        stop.cancel()
    }
    // The stream ends early with `nil` when the calling task is cancelled.
    for await result in results { return result }
    return nil
}
