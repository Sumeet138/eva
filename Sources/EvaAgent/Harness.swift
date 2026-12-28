// The agent harness: runs a desktop task with live speech and accessibility steering.
// `HarnessRun` holds the loop.

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

/// Presentation state is explicit so provider text cannot change the activity indicator.
public enum Activity: Equatable, Sendable {
    case idle
    /// A local subscription CLI (e.g. `agy acp`, `codex app-server`, `claude`) is booting for the first time.
    case startingCli
    case reading, thinking, acting, watching, verifying

    /// The debug name, which the status text uses.
    var name: String {
        switch self {
        case .idle: "Idle"
        case .startingCli: "StartingCli"
        case .reading: "Reading"
        case .thinking: "Thinking"
        case .acting: "Acting"
        case .watching: "Watching"
        case .verifying: "Verifying"
        }
    }
}

public struct LiveStatus: Equatable, Sendable {
    public struct ActionFlash: Equatable, Sendable {
        /// When the first action of the burst began. Actions less than 1.4 s apart are one burst.
        public var began: Date
        /// When the latest action of the burst began.
        public var last: Date
        public var label: String
    }

    public var activity = Activity.idle
    /// Local time of the latest reply, `HH:MM:SS`.
    public var outputClock = ""
    /// The action being shown. `nil` while the agent only reads, waits or thinks.
    public var actionFlash: ActionFlash?
    public var running = false
    /// "Offline - retrying 1/3" while waiting to retry.
    public var offlineRetry: String?
    public var step = 0
    public var goal = ""
    public var statusText = ""
    public var lastRunId: String?
    /// Row 2 in Dynamic Notch: live streaming / latest reasoning thought
    public var thinkingText = ""
    /// Row 3 in Dynamic Notch: latest active tool call / action summary
    public var toolText = ""
    /// Expanded Row 3 log: recent tool calls with timings in this session
    public var toolHistory: [String] = []
    /// Row 4 in Dynamic Notch: latest response / answer transcript from Eva
    public var outputText = ""
    /// When `outputText` was last updated (keeps the notch gently open to read responses)
    public var outputUpdatedAt: Date?
    /// Compact network warning badge shown in Notch & Companion when internet is degraded/offline
    public var networkBadge: String?
    /// Actionable user-facing network guidance when internet health drops
    public var networkPrompt: String?

    public init() {}

    mutating func publishReply(_ text: String) {
        let now = Date()
        let time = Calendar.current.dateComponents([.hour, .minute, .second], from: now)
        outputText = text
        outputClock = String(format: "%02d:%02d:%02d", time.hour ?? 0, time.minute ?? 0, time.second ?? 0)
        outputUpdatedAt = now
    }

    mutating func beginTool(_ tool: String, _ args: JSONValue) {
        activity = switch tool {
        case "wait", "watch_dom": .watching
        case "inspect", "screenshot", "snippet": .reading
        default: .acting
        }
        let label = actionCaption(tool, args)
        let now = Date()
        let began = actionFlash.flatMap { now.timeIntervalSince($0.last) < 1.4 ? $0.began : nil } ?? now
        actionFlash = activity == .acting ? ActionFlash(began: began, last: now, label: label) : nil
        toolText = "\(label)…"
    }

    /// Keeps the 10 latest entries.
    mutating func logTool(_ entry: String) {
        toolHistory.append(entry)
        if toolHistory.count > 10 { toolHistory.removeFirst() }
    }

    mutating func setNetwork(_ net: NetworkSnapshot) {
        networkBadge = net.notchBadge
        networkPrompt = net.userPrompt
    }
}

/// The live status, shared by every copy of a harness.
public final class LiveStatusStore: Sendable {
    private let status = Shared(LiveStatus())

    public init() {}

    public var current: LiveStatus { status.with { $0 } }

    @discardableResult
    public func update<T>(_ change: (inout LiveStatus) throws -> T) rethrows -> T { try status.with(change) }
}

public struct SessionTurn: Equatable, Sendable {
    public var goal: String
    public var summary: String

    public init(goal: String, summary: String) {
        self.goal = goal
        self.summary = summary
    }
}

/// How a run ended. Pass it to the next run as `resume` to continue the session.
public struct AgentRunOutcome: Sendable {
    public var runId: String
    public var latestInput: SteerEvent
    public var usedProvider: Bool
    public var providerTurnsInSession: Int
    public var modelSignature: String
    public var modelLabel: String
    /// The latest 14 turns of the session.
    public var history: [SessionTurn]
    public var totalHistoryTurns: Int
    public var compacted: CompactedMemory?
    public var recentActions: [String]
    public var success: Bool
    public var summary: String
    public var stepsTaken: Int
    var pendingTasks: [Agenda.Paused]
    var cancelEpoch: UInt64
    public var taskRecord: TaskRecord?
    public var totalMs: UInt64
    /// What was done for the last goal, in case the next words correct it.
    var effects: [Effect] = []
    /// What an ended task may have left on the screen that nobody wants any more.
    var leftover: Overturned?
}

/// Everything the harness reads from the desktop by itself. Tests replace it.
struct HarnessDesktop: Sendable {
    /// The window in front, 0 for none. Blocks.
    var foreground: @Sendable () -> Int
    var snapshotForeground: @Sendable (_ maxNodes: Int) async throws -> UiSnapshot
    var snapshotWindow: @Sendable (_ hwnd: Int, _ maxNodes: Int) async throws -> UiSnapshot
    var listWindows: @Sendable () async throws -> [WindowInfo]
    var queryControls: @Sendable (_ hwnd: Int, _ roles: [String], _ nameHint: String?, _ limit: Int) async throws -> [UiNode]
    var readTextRows: @Sendable (_ elementId: String) async throws -> [String]
    /// Blocks.
    var screenshot: @Sendable (ScreenResolution, ScreenshotScope, [SomCandidate]) throws -> (
        screenshot: ScreenshotResult, badges: [SomCandidate])
    /// Blocks.
    var rawFrame: @Sendable () throws -> RawBgraFrame
    var appNotes: @Sendable () -> AppNotesStore
    /// All windows on the screen, front to back. Blocks.
    var shownWindows: @Sendable () -> [ShownWindow]

    static func live(_ uia: UiaEngine) -> HarnessDesktop {
        HarnessDesktop(
            foreground: { foregroundWindowRect()?.hwnd ?? 0 },
            snapshotForeground: { try await uia.snapshotForeground(maxNodes: $0) },
            snapshotWindow: { try await uia.snapshotWindow(hwnd: $0, maxNodes: $1) },
            listWindows: { try await uia.listWindows() },
            queryControls: { try await uia.queryControls(hwnd: $0, roles: $1, nameHint: $2, limit: $3) },
            readTextRows: { try await uia.readTextRows($0) },
            screenshot: { try captureScreenshotWithSom($0, $1, [], $2) },
            rawFrame: { try captureRawBgraFrame(.p480, .window) },
            appNotes: { AppNotesStore.load() }, shownWindows: { EvaAccessibility.shownWindows() })
    }
}

/// Copies share the status, the traces, the hub and the lens, so any copy can start, watch or stop a run.
public struct AgentHarness: Sendable {
    public typealias ContextSync = @Sendable (_ windowTitle: String, _ labels: [String]) -> Void
    /// Asks the user about a consequential action and blocks until they answer. `true` allows it.
    public typealias ConfirmHandler = @Sendable (_ action: String, _ target: String, _ detail: String) -> Bool

    public var providers: ProviderEngine
    public var executor: ToolExecutor
    public var traces: TraceStore
    public var hub: SteeringHub
    public let liveStatus = LiveStatusStore()
    /// Turned on while changes on screen should be sent to the hub.
    public var domWatchFlag: AtomicFlag?
    public var preparer = SessionPreparer()
    public var verifier = VerificationTracker()
    public var lens = EvaLensStore()
    public var contextSync: ContextSync?
    /// Optional native confirmation hook for consequential actions (the un-bypassable Confirm dialog).
    public var confirmHandler: ConfirmHandler?
    var desktop: HarnessDesktop

    public init(providers: ProviderEngine, executor: ToolExecutor, traces: TraceStore, hub: SteeringHub) {
        self.providers = providers
        self.executor = executor
        self.traces = traces
        self.hub = hub
        desktop = .live(executor.uia)
    }

    private func with(_ change: (inout AgentHarness) -> Void) -> AgentHarness {
        var copy = self
        change(&copy)
        return copy
    }

    public func withConfirmHandler(_ handler: @escaping ConfirmHandler) -> AgentHarness {
        with { $0.confirmHandler = handler }
    }

    public func withDomWatchFlag(_ flag: AtomicFlag) -> AgentHarness { with { $0.domWatchFlag = flag } }
    public func withLensStore(_ lens: EvaLensStore) -> AgentHarness { with { $0.lens = lens } }
    public func withContextSync(_ sync: @escaping ContextSync) -> AgentHarness { with { $0.contextSync = sync } }

    // MARK: Status

    public func status() -> LiveStatus { liveStatus.current }

    public func setStatusText(_ text: String) { liveStatus.update { $0.statusText = text } }

    /// Concurrently prepares foreground snapshot, network health, and coalesced provider
    /// readiness on mic activation or filler speech ("Uh, can you...") with zero planning turns.
    public func prepareForActivation(_ cfg: AppConfig) async {
        executor.uia.setExcludedApps(cfg.excludedApps)
        executor.apps.launchPreference = LaunchPreference(
            desktopFirst: cfg.preferDesktopApps, byName: cfg.launchPreferences)
        let ctx = await preparer.prepareConcurrent(
            uia: executor.uia, providers: providers.forAccount(cfg.accountId(cfg.provider)), cfg: cfg, hub: hub,
            skipSnapshot: false, validateReply: isReadyReply)
        liveStatus.update { $0.setNetwork(ctx.network) }
        if let snap = ctx.snapshot { recordSnapshotVisit(snap) }
    }

    /// Probes internet reachability/RTT and updates (or clears) the live network status badge
    /// & actionable prompt in both Dynamic Notch and Companion App.
    @discardableResult
    public func refreshNetworkStatus(_ cfg: AppConfig, force: Bool) async -> NetworkSnapshot {
        let net = await networkHealth(providers.forAccount(cfg.accountId(cfg.provider)), cfg, force: force)
        liveStatus.update {
            if cfg.networkHealthMonitoring {
                $0.setNetwork(net)
            } else {
                $0.networkBadge = nil
                $0.networkPrompt = nil
            }
        }
        return net
    }

    func networkHealth(_ providers: ProviderEngine, _ cfg: AppConfig, force: Bool) async -> NetworkSnapshot {
        cfg.networkHealthMonitoring
            ? await providers.networkMonitor.probe(force: force) : providers.networkMonitor.snapshot()
    }

    // MARK: Running

    /// Runs a desktop task with live speech and accessibility steering.
    public func runTask(_ goal: String, _ cfg: AppConfig, pinnedHwnd: Int? = nil) async throws -> AgentRunOutcome {
        let events = hub.subscribe()
        return try await runWithEvents(
            .textFinal(goal, words: goal.splitWhitespace().count), cfg, pinnedHwnd: pinnedHwnd, resume: nil, events)
    }

    /// Runs `input` until it is done, stopped or failed. Throws only when another task is already active.
    /// `events` must come from `hub.subscribe()`. Events that the run did not use stay in it for the next run.
    /// Cancelling the calling task stops the run like `hub.requestCancel()`.
    public func runWithEvents(
        _ input: SteerEvent, _ cfg: AppConfig, pinnedHwnd: Int? = nil, resume: AgentRunOutcome? = nil,
        _ events: BroadcastReceiver<SteerEvent>
    ) async throws -> AgentRunOutcome {
        var input = input
        input.text = input.text.trimmed()
        let started = ContinuousClock.now
        try liveStatus.update {
            if $0.running { throw EvaError("Another task is already active") }
            hub.resetForRun()
            hub.hasActiveTask = true
            $0.running = true
            $0.activity = .reading
            $0.outputText = ""
            $0.outputClock = ""
            $0.actionFlash = nil
            $0.outputUpdatedAt = nil
        }
        // `running` ALWAYS resets, so the Notch Stop button and the runner can NEVER get stuck!
        defer {
            hub.hasActiveTask = false
            liveStatus.update {
                $0.running = false
                $0.offlineRetry = nil
                $0.activity = .idle
            }
            domWatchFlag?.store(false)
        }
        executor.uia.setExcludedApps(cfg.excludedApps)
        executor.apps.launchPreference = LaunchPreference(
            desktopFirst: cfg.preferDesktopApps, byName: cfg.launchPreferences)
        let run = HarnessRun(self, input, cfg, pinnedHwnd, resume, events, started)
        return await run.run()
    }

    /// `snap` must have passed `withholding`.
    func recordSnapshotVisit(_ snap: UiSnapshot) {
        if snap.isExcludedWindow || isSelfWindow(snap.window) || snap.window.title.trimmed().isEmpty { return }
        let url = snap.nodes.first { $0.role == "doc" }?.value.flatMap { $0.containsText("://") ? $0 : nil }
        executor.memory.recordVisit(
            url: url, tabTitle: snap.browserTabs.first(where: \.isSelected)?.title ?? "",
            windowTitle: snap.window.title, processName: snap.window.processName)
        guard let contextSync else { return }
        var labels: [String] = []
        func add(_ s: String) { if !s.trimmed().isEmpty { labels.append(s) } }
        for w in snap.openWindows.prefix(10) {
            add(w.title)
            add(String(w.processName.strippingSuffix(".exe") ?? w.processName.strippingSuffix(".EXE") ?? w.processName[...]))
        }
        for t in snap.browserTabs.prefix(12) { add(t.title) }
        for n in snap.nodes.prefix(24) { add(n.name) }
        contextSync(snap.window.title, labels)
    }
}
