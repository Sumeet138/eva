// The parts behind both `gui` and `run`, put together the way `run_gui` and `run_cli_task` do.
import EvaAccessibility
import EvaAgent
import EvaCore
import EvaDesktop
import EvaProviders

struct EvaRuntime: Sendable {
    let hub: SteeringHub
    let traces: TraceStore
    let apps: AppCatalog
    let cursor: CursorAnimator?
    let providers: ProviderEngine
    /// Releasing it ends the watching.
    let watcher: UiaEventWatcher
    var harness: AgentHarness

    init(hub: SteeringHub, config: AppConfig, showsCursor: Bool, confirm: @escaping AgentHarness.ConfirmHandler) {
        self.hub = hub
        traces = TraceStore()
        apps = AppCatalog.newIndexed()
        cursor = showsCursor ? CursorAnimator.start(hub: hub, humanOverride: config.humanOverrideEnabled) : nil
        providers = ProviderEngine()
        let uia = UiaEngine.start()
        watcher = UiaEventWatcher.start(uia: uia, hub: hub, debounceMs: config.domDebounceMs)
        let executor = ToolExecutor(uia: uia, cursor: cursor, apps: apps).withUiaSignal(watcher.changeSignal)
        harness = AgentHarness(providers: providers, executor: executor, traces: traces, hub: hub)
            .withConfirmHandler(confirm)
    }

    func stopSequence(stopListening: @escaping @Sendable () -> Void = {}) -> StopSequence {
        StopSequence(StopSequence.Steps(
            isRunning: { [harness] in harness.status().running },
            releaseInputs: { emergencyReleaseAllInputs() },
            cancel: { [hub] in hub.requestCancel() },
            stopListening: stopListening,
            clearLens: { [harness] in harness.lens.clear() },
            setStatus: { [harness] in harness.setStatusText($0) }))
    }
}
