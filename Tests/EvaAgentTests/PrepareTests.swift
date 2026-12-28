import EvaAccessibility
import EvaCore
import EvaProviders
import Testing
@testable import EvaAgent

@Suite struct PrepareTests {
    @Test func reusesFreshSnapshotAndDropsStaleOrInvalidatedOnes() {
        let prep = SessionPreparer()
        #expect(prep.freshSnapshot(maxAge: .milliseconds(350)) == nil)
        prep.storeSnapshot(UiSnapshot(window: WindowInfo(hwnd: 12, title: "Calculator")))
        #expect(prep.freshSnapshot(maxAge: .seconds(2))?.window.title == "Calculator")
        prep.invalidateSnapshot()
        #expect(prep.freshSnapshot(maxAge: .seconds(2)) == nil)
    }

    /// `skipSnapshot` keeps this away from real windows, and the empty model stops before any provider starts.
    private func prepare(_ hub: SteeringHub) async -> PreparedContext {
        var cfg = AppConfig()
        cfg.model = ""
        cfg.networkHealthMonitoring = false
        return await SessionPreparer().prepareConcurrent(
            uia: .start(), providers: ProviderEngine(), cfg: cfg, hub: hub, skipSnapshot: true,
            validateReply: { _ in true })
    }

    @Test func reportsTheProviderErrorAndStop() async {
        func message(_ context: PreparedContext) -> String? {
            if case .failure(let error) = context.readiness { error.message } else { nil }
        }
        let hub = SteeringHub()
        #expect(message(await prepare(hub)) == "No model selected. Choose a model in Settings.")
        hub.requestCancel()
        #expect(message(await prepare(hub)) == "Cancelled by user.")
    }

    @Test func stopDoesNotWaitForWorkThatIgnoresCancellation() async {
        let hub = SteeringHub()
        #expect(await runUnlessCancelled(hub) { 7 } == 7)

        let started = ContinuousClock.now
        let result = await runUnlessCancelled(hub) { () -> Int in
            hub.requestCancel()
            await Task.detached { try? await Task.sleep(for: .seconds(5)) }.value
            return 1
        }
        #expect(result == nil)
        #expect(ContinuousClock.now - started < .seconds(4))
    }

    @Test func cancellingTheCallerEndsTheWait() async {
        let task = Task {
            await runUnlessCancelled(SteeringHub()) { () -> Int in
                try? await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        let started = ContinuousClock.now
        _ = await task.value
        #expect(ContinuousClock.now - started < .seconds(10))
    }
}
