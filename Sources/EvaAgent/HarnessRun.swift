// One run of the agent loop. Each pass through `turn()` is one planning turn:
// apply a change of task, drain speech, try to act locally, ask the model, then run its steps.

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

let maxAcpTurnsBeforeRollover = 10
let precompactTriggerTurn = 7
let maxVisualVerifyPasses = 2

/// Only the task that calls `run()` touches the state. Work in other tasks gets copies and reports through `bell`.
final class HarnessRun {
    /// What the loop does next. `nil` from a phase means: go on with the next phase of this turn.
    enum Flow { case again, finish }

    /// State of one planning turn.
    struct Turn {
        /// Step number in the trace.
        var step: Int
        /// The task runs until the user says stop.
        var isContinuous: Bool
        /// Notes about speech and DOM changes for the next prompt.
        var steerNotes: [String] = []
        /// Notes about the attached picture and canvas coordinates.
        var visionNote = ""
        /// The blank Paint canvas, when there is one.
        var paper: Rect?
        var isPaintPlan = false
        var isPaintReview = false
        var planRevision: UInt64 = 0
        /// The goal as it was when the model was asked.
        var plannedFor: SteerEvent
        /// The user asked for something that makes the planned steps out of date.
        var planRevised = false
        /// The goal after the user added to it while the model or a tool ran.
        var steered: SteerEvent?
        /// New words came from another session, such as a typed command after a spoken one.
        var isFromElsewhere = false
        /// Notices that arrived between the user's words. They never change a plan.
        var screenChanges: [SteerEvent] = []
        var domChanged = false
        /// Results of actions that ran while the model was still writing.
        var streamedReports: [String] = []
        var firstPress: FirstPressPrefetch?
    }

    let harness: AgentHarness
    let cfg: AppConfig
    /// Shows nothing of excluded apps.
    let desktop: HarnessDesktop
    let pinnedHwnd: Int?
    let resume: AgentRunOutcome?
    let events: BroadcastReceiver<SteerEvent>
    let started: ContinuousClock.Instant
    let bell: Bell
    let providers: ProviderEngine
    let runId: String
    let offset: Int
    let modelSignature: String
    let modelLabel: String

    var hub: SteeringHub { harness.hub }
    var traces: TraceStore { harness.traces }
    var executor: ToolExecutor { harness.executor }
    var status: LiveStatusStore { harness.liveStatus }

    /// An event that was looked at but not used yet.
    private var peeked: SteerEvent?

    // The task
    var input: SteerEvent
    var intent = IntentState()
    /// Something was done since `lastSnap` was taken, so look again before asking the model.
    var isScreenStale = false
    var committedPrefix = ""
    var taskRecord: TaskRecord
    /// Unfinished tasks. Never queues stale model steps or screen coordinates: resuming always starts from a
    /// fresh observation.
    var pending: [Agenda.Paused] = []
    var transition: Agenda.Change?
    var round = 0
    var stepsTaken = 0
    var success = false
    var summary = ""

    // What was observed and done
    var lastSnap: UiSnapshot? {
        didSet {
            let isSameWindow = lastSnap != nil && lastSnap?.window.hwnd == oldValue?.window.hwnd
            if !isSameWindow { intent.aim = nil }
            if !isSameWindow || lastSnap?.nodes.contains(where: \.hasFocus) == true { typedInto = nil }
        }
    }
    /// The control that the last step clicked or typed into, until a newer snapshot shows where the focus is.
    var typedInto: UiNode?
    var gate = ExecutionGate()
    var progress = Progress()
    var escalation = EscalationTracker(maxEscalationsPerRun: 2)
    var botGame: Bot.Game?
    var lastReport = ""
    var recoveryNote = ""
    var lastToolSignature = ""
    var repeatCount = 0
    var modelExecutedActions = 0
    var unexecutedDoneRejects = 0
    var missingVisualChecks = 0
    var activeCanvasTool = "Shape"
    var lastCanvasClick: (x: Int, y: Int)?
    var lastHotkeyWasSelectAll = false

    // Vision
    var pendingImages: [ChatImage] = []
    var lensPrompt: String?
    var sawVisualOnLastTurn = false
    /// The attached picture shows the result of an action.
    var hasVerificationFrame = false
    var needsVisualVerify = false
    var verifyPasses = 0

    // The model
    var modelReady = false
    var needsSession = true
    var usedProvider = false
    var providerTurnsInSession = 0
    var providerBlocked = false
    var parseFailures = 0
    var remindedRenderer = false
    var offlineAttempts = 0
    var switchedModel: AgentRunOutcome?
    var continuation: AgentRunOutcome?
    var handoffPacket: String?
    var memory = SessionMemory()
    let precompacted = Shared<CompactedMemory?>(nil)
    var precompactLaunched = false
    var appNotes = AppNotesStore()
    /// Stop requests before the run started do not count.
    var cancelEpoch: UInt64 = 0

    // Metrics
    var firstDispatchRecorded = false
    var firstEffectRecorded = false
    var execTotalMs: UInt64 = 0
    var verifyTotalMs: UInt64 = 0
    var modelCalls = 0
    var localActions = 0
    var streamedActions = 0
    var screenshotBytes: UInt64 = 0
    var startedBeforeSpeechEnd = false
    var verificationState = VerificationState.executed
    /// A check of the result ran and passed, and nothing was done on the desktop since.
    var checkPassed = false

    init(
        _ harness: AgentHarness, _ input: SteerEvent, _ cfg: AppConfig, _ pinnedHwnd: Int?, _ resume: AgentRunOutcome?,
        _ events: BroadcastReceiver<SteerEvent>, _ started: ContinuousClock.Instant
    ) {
        self.harness = harness
        self.input = input
        self.cfg = cfg
        desktop = harness.desktop.withholding(cfg.excludedApps)
        self.pinnedHwnd = pinnedHwnd
        self.resume = resume
        self.events = events
        self.started = started
        bell = Bell(harness.hub)
        taskRecord = .fromUtterance(input)
        let account = cfg.accountId(cfg.provider)
        providers = harness.providers.forAccount(account)
        modelLabel = cfg.modelPillLabel()
        let accountName = account.map { "Some(\($0.hyphenated))" } ?? "None"
        modelSignature = "\(cfg.provider.id):\(cfg.model):\(cfg.reasoningEffort.asStr):\(accountName)"

        let traces = harness.traces
        if let id = resume?.runId, let step = traces.resume(id, goal: input.text) {
            traces.updateModelInfo(id, provider: cfg.provider.id, model: cfg.model, effort: cfg.reasoningEffort.asStr)
            (runId, offset) = (id, step)
        } else {
            runId = traces.startRun(RunTrace(
                goal: input.text, provider: cfg.provider.id, model: cfg.model,
                reasoningEffort: cfg.reasoningEffort.asStr))
            offset = 0
        }
    }

    func run() async -> AgentRunOutcome {
        await setUp()
        while await turn() == .again {}
        return finish()
    }

    // MARK: - Stop, waiting and events

    var isStopped: Bool { hub.isCancelled || Task.isCancelled }

    /// The time since the run started.
    var runMs: UInt64 { elapsedMs(since: started) }

    /// Runs `work` and gives up on it as soon as Stop fires.
    func untilStopped<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async -> T? {
        await runUnlessCancelled(hub) { try? await work() } ?? nil
    }

    func pause(_ ms: Int) async { _ = await untilStopped { try await Task.sleep(for: .milliseconds(ms)) } }

    func look(_ maxNodes: Int = 90) async -> UiSnapshot? {
        await untilStopped { [desktop] in try await desktop.snapshotForeground(maxNodes) }
    }

    /// Lets go of all keys and buttons and discards the plan.
    func acknowledgeStop() {
        let start = ContinuousClock.now
        releaseInputs()
        gate.onCancel()
        let ms = elapsedMs(since: start)
        metrics { $0.cancelAckMs = ms }
    }

    func releaseInputs() { executor.input.raw.releaseAll() }

    /// Waits while the user has the mouse and keyboard, with Eva's keys and buttons let go.
    /// Afterwards the screen is read again and the model is told, since the user may have changed it.
    /// Returns false when Eva never lost control.
    @discardableResult
    func yieldToUser(_ step: Int) async -> Bool {
        guard !InputOwnership.shared.mayPost().allowed else { return false }
        let start = ContinuousClock.now
        releaseInputs()
        harness.setStatusText("You're in control · \(cfg.hotkeys.toggleNotch) hands back")
        while !isStopped, !InputOwnership.shared.mayPost().allowed { await pause(50) }
        let ms = elapsedMs(since: start)
        log(step, .statusUpdate, "User took control", "Eva sent no input for \(ms) ms.", ms: ms)
        isScreenStale = true
        recoveryNote = "The user took control of the mouse and keyboard for \(ms) ms and may have changed the screen. "
            + "Inspect the current UI before acting, and do not repeat what is already done."
        return true
    }

    /// Ends `job` after Stop. A blocking desktop call may still be on its thread, so it gets a moment to see Stop as well.
    func halt<T>(_ job: Job<T>) async {
        job.cancel()
        // When only the calling task was cancelled, tell the tool too: gestures end early on the hub's flag.
        if !hub.isCancelled { hub.requestCancel() }
        acknowledgeStop()
        // A task of its own, because sleeping fails at once when the calling task was cancelled.
        await Task.detached {
            for _ in 0..<50 where job.result == nil { try? await Task.sleep(for: .milliseconds(5)) }
        }.value
        releaseInputs()
    }

    /// Ends `job` because the user wants something else. Waits for the desktop call that is running, if any, so
    /// that it cannot mix with the next action.
    func abandon<T>(_ job: Job<T>) async {
        job.cancel()
        while job.result == nil {
            if isStopped { return await halt(job) }
            await bell.wait()
        }
        releaseInputs()
    }

    /// The next event of any kind that is already there. Only `listen` takes events, so they are judged in order.
    func nextEvent() -> SteerEvent? {
        if let event = peeked {
            peeked = nil
            return event
        }
        while true {
            do { return try events.tryRecv() } catch BroadcastError.lagged { continue } catch { return nil }
        }
    }

    func hasEvents() -> Bool {
        peeked = nextEvent()
        return peeked != nil
    }

    // MARK: - Reporting

    func log(_ step: Int, _ kind: TraceEventKind, _ title: String, _ content: String = "", ms: UInt64? = nil) {
        let event = TraceEvent(step: step, kind: kind, title: title, content: content)
        traces.pushEvent(runId, ms.map(event.withDuration) ?? event)
    }

    func logTool(_ step: Int, _ kind: TraceEventKind, _ title: String, _ tool: String, _ args: JSONValue) {
        traces.pushEvent(runId, TraceEvent(step: step, kind: kind, title: title, content: "").withTool(tool, args: args))
    }

    func metrics(_ change: (inout RunMetrics) -> Void) { traces.updateMetrics(runId, change) }

    func recordFirstDispatch() {
        if firstDispatchRecorded { return }
        firstDispatchRecorded = true
        let ms = runMs
        metrics { $0.firstDispatchMs = ms }
    }

    func recordFirstEffect() {
        if firstEffectRecorded { return }
        firstEffectRecorded = true
        let ms = runMs
        metrics { $0.firstEffectMs = ms }
    }

    func watchDom(_ on: Bool) { harness.domWatchFlag?.store(on) }

    func warmUp() {
        Task { [providers, cfg] in
            try? await providers.warmUpSession(
                cfg.provider, model: cfg.model, effort: cfg.reasoningEffort, systemPrompt: systemPrompt())
        }
    }

    /// Merges an event into the goal of the turn.
    func applySteer(_ ev: SteerEvent, _ turn: inout Turn) {
        switch ev.source {
        case .voicePartial, .voiceFinal, .textPartial, .textFinal:
            applyCumulativeVoiceUpdate(&input, &committedPrefix, ev)
            traces.updateGoal(runId, input.text)
            status.update { $0.goal = input.text }
            log(turn.step, .wordSteer,
                "\(ev.isFinal ? "Final Utterance Steer" : "Live 3-Word Steer") (\(input.wordCount) words)",
                "Full: \"\(input.text)\"\(ev.delta.map { " | New: \"\($0)\"" } ?? "")")
            turn.steerNotes.append("[LIVE USER STEER]: Full cumulative goal is now: \"\(input.text)\"")
        case .domChange:
            guard let change = screenChange(ev) else { return }
            log(turn.step, .domChangeSteer, "Live UIA DOM Change", change)
            turn.steerNotes.append("[DOM CHANGED]:\n\(ScreenContent.wrap(change))")
        case .systemRecovery:
            turn.steerNotes.append("[SYSTEM]: \(ev.text)")
        }
    }

    /// The text of a change on screen, unless it may come from an excluded app.
    func screenChange(_ ev: SteerEvent) -> String? {
        lastSnap?.isExcludedWindow == true || cfg.isAppExcluded(processName: "", windowTitle: ev.text) ? nil : ev.text
    }

    // MARK: - Start

    private func setUp() async {
        watchDom(cfg.domEventSteering)
        status.update {
            $0.step = 0
            $0.goal = input.text
            $0.statusText = "Starting: \(input.text)"
            $0.thinkingText = ""
            $0.toolText = ""
            $0.lastRunId = runId
        }
        let previous = resume.flatMap { $0.runId == runId ? $0 : nil }
        continuation = previous.flatMap { input.extends($0.latestInput) ? $0 : nil }
        if continuation != nil {
            log(offset, .wordSteer, "Live continuation (\(input.wordCount) words)", "Full: \"\(input.text)\"")
        } else {
            log(offset, .runStarted, "Started (\(cfg.provider.shortName) · \(cfg.model))", "Goal: \(input.text)")
        }

        lastSnap = await firstSnapshot()
        startTaskRecord(previous)
        if let onset = input.speechOnsetMs {
            let ms = runMs
            metrics {
                $0.speechOnsetMs = onset
                if input.isFinal { $0.finalTranscriptMs = ms } else { $0.firstIntentMs = ms }
            }
        }
        if lastSnap != nil { gate.noteDomRefreshed() }

        await pickUpLens()
        if let snap = lastSnap {
            harness.recordSnapshotVisit(snap)
            log(offset, .domSnapshot, "Initial UIA DOM (\(snap.nodes.count) nodes)", snap.toCompactPrompt(maxNodes: 90),
                ms: snap.capturedMs)
        }

        // Roll over the underlying ACP LLM context every 10 turns (or on model switch) so turn #92
        // stays just as fast as turn #1 (~2s instead of 14s!). At turn 7 (70% full), fire an async
        // background sidecar pre-compactor + standby session pre-warm so Turn 10 swaps with 0ms stall!
        if let previous, previous.usedProvider, previous.modelSignature == modelSignature,
           previous.providerTurnsInSession < maxAcpTurnsBeforeRollover {
            needsSession = false
            usedProvider = true
            providerTurnsInSession = previous.providerTurnsInSession
        }
        if let resume {
            memory = SessionMemory(
                compacted: previous?.compacted, turns: resume.history,
                totalTurns: max(resume.totalHistoryTurns, resume.history.count), actions: resume.recentActions,
                totalActions: resume.recentActions.count)
        }
        if let previous, previous.modelSignature != modelSignature { handOff(from: previous) }
        if let resume { inheritEffects(from: resume) }

        cancelEpoch = hub.cancelEpoch
        if let previous, previous.cancelEpoch == cancelEpoch { pending = previous.pendingTasks }
        modelReady = providers.isReadyCached(
            cfg.provider, byok: cfg.api(), model: cfg.model, effort: cfg.reasoningEffort, ttl: readinessTtl)
        appNotes = desktop.appNotes()
    }

    /// Resolves an active Eva Lens visual selection ONCE (ShowMe / AssistMe / DoIt)
    private func pickUpLens() async {
        guard let selection = harness.lens.current(), selection.id != intent.lensId,
              let resolved = await untilStopped({ [self] in await resolveLens(selection) })
        else { return }
        intent.lensId = selection.id
        intent.pinned = (resolved.sourceNodes + resolved.destNodes).filter(isTextField)
        let mode = switch selection.mode {
        case .showMe: "ShowMe"
        case .assistMe: "AssistMe"
        case .doIt: "DoIt"
        }
        log(offset, .lensSelection, "Eva Lens (\(mode))", resolved.promptBlock)
        lensPrompt = resolved.promptBlock
        if let crop = resolved.cropImage {
            screenshotBytes += UInt64(crop.base64Data.utf8.count)
            pendingImages.append(crop)
        }
    }

    /// Never reads or captures a selection that touches an excluded app.
    private func resolveLens(_ selection: LensSelection) async -> ResolvedLensContext {
        let apps = cfg.excludedApps, windows = (try? await offload { [desktop] in desktop.shownWindows() }) ?? []
        let targets = [selection.windowHwnd, selection.destWindowHwnd]
        let b = selection.gesture.physicalBounds
        // The crop has a margin of 24 points.
        let area = Rect(left: b.left - 24, top: b.top - 24, right: b.right + 24, bottom: b.bottom + 24)
        if isExcludedApp(apps, processName: "", windowTitle: selection.windowTitle)
            || windows.contains(where: { targets.contains($0.info.hwnd) && $0.info.isExcluded(by: apps) })
            || showsExcludedApp(area, windows, apps) {
            return ResolvedLensContext(
                selection: selection, sourceNodes: [], destNodes: [], cropImage: nil,
                promptBlock: "[EVA LENS SELECTION]: \(excludedWindowNotice)\n")
        }
        return await resolveLensSelection(executor.uia, selection)
    }

    var readinessTtl: Duration { .seconds(max(cfg.readinessTtlSecs, 15)) }

    func earlyLaunch() -> LocalLaunch? { Local.earlyLaunch(input, executor.apps) }

    /// The foreground (or pinned sandbox) DOM, from the preparer's cache when that is fresh.
    /// Pressing Stop during a heavy browser scan aborts it at once.
    private func firstSnapshot() async -> UiSnapshot? {
        if let hwnd = pinnedHwnd {
            return await untilStopped { [executor, desktop] in
                try? await offload { try executor.focusHwnd(hwnd) }
                try await Task.sleep(for: .milliseconds(80))
                return try await desktop.snapshotWindow(hwnd, 90)
            }
        }
        if let cached = harness.preparer.freshSnapshot(maxAge: .milliseconds(350)) {
            return cached.withholding(cfg.excludedApps)
        }
        return earlyLaunch() == nil ? await look() : nil
    }

    /// A structured record preserving constraints, target bindings, pending draft slots,
    /// and recent canvas shape geometry across consecutive turns in the same session.
    private func startTaskRecord(_ previous: AgentRunOutcome?) {
        if var record = previous?.taskRecord {
            if record.tryFillPendingDraft(input) {
                log(offset, .localDecision, "Filled pending draft slot", record.statusReport())
            } else {
                record.ingestUtterance(input)
            }
            taskRecord = record
        } else if let shapes = resume?.taskRecord?.canvasShapes, lastSnap.map(isCanvasAppSnap) == true {
            taskRecord.canvasShapes = shapes
        }
    }

    /// T3-style provider context handoff when the user switches provider/model mid-session.
    private func handOff(from prev: AgentRunOutcome) {
        switchedModel = prev
        var packet = "[PROVIDER CONTEXT HANDOFF]\nSwitched from \(prev.modelLabel) to \(modelLabel) inside the SAME continuous session.\nContinue seamlessly from the current desktop state without repeating already completed work.\n"
        if !prev.history.isEmpty {
            packet += "Prior completed turns handed off:\n"
            for (i, h) in prev.history.suffix(6).enumerated() {
                packet += "\(i + 1). User: \"\(h.goal)\" -> \(h.summary)\n"
            }
        }
        if !prev.recentActions.isEmpty {
            packet += "Recent actions already executed:\n"
            packet += ScreenContent.wrap(prev.recentActions.suffix(8).map { "- \($0)\n" }.joined()) + "\n"
        }
        packet += memoryContext(maxChars: 1100)
        log(offset, .contextHandoff, "Handoff · \(prev.modelLabel) → \(modelLabel)",
            "Handed off \(prev.history.count) turn(s) and \(prev.recentActions.count) action(s) from \(prev.modelLabel) -> \(modelLabel)")
        handoffPacket = packet
    }

    // MARK: - One turn

    private func turn() async -> Flow {
        if cfg.model.trimmed().isEmpty {
            summary = "No model selected. Choose a model in Settings."
            log(offset, .error, "Model required", summary)
            return .finish
        }
        if isStopped {
            acknowledgeStop()
            success = false
            summary = "Cancelled by user."
            return .finish
        }
        if intent.isDismissed {
            summary = "Ignored speech that was not meant for Eva."
            log(offset + stepsTaken, .statusUpdate, "Ignored", summary)
            return .finish
        }
        if let change = transition {
            transition = nil
            if let flow = await apply(change) { return flow }
        }

        round += 1
        let isContinuous = isContinuousUntilStopGoal(input.text)
        if !isContinuous && cfg.maxSteps > 0 && round > cfg.maxSteps { return .finish }
        stepsTaken += 1
        var turn = Turn(step: offset + stepsTaken, isContinuous: isContinuous, plannedFor: input)
        if isStopped { return finishCancelled(turn) }
        // Nothing is planned on a screen the user is still changing.
        if await yieldToUser(turn.step), isStopped { return finishCancelled(turn) }

        precompactInBackground()
        rollOver(turn)
        status.update { $0.step = turn.step }

        let launch = round == 1 && pinnedHwnd == nil ? earlyLaunch().map { (input: input, action: $0) } : nil
        if let flow = await drainSpeech(&turn) { return flow }
        // Only the model can clean up after a corrected request, so it has to hear of it first.
        let mustCleanUp = intent.overturned?.leavesContent == true
        if intent.overturned?.reason == .corrected { await pickUpLens() }
        if lastReport.isEmpty && pinnedHwnd == nil && !mustCleanUp, let flow = await actLocally(&turn, launch) { return flow }
        if isScreenStale || (lastSnap == nil && pinnedHwnd == nil) {
            let snap = if let hwnd = pinnedHwnd {
                await untilStopped { [desktop] in try await desktop.snapshotWindow(hwnd, 90) }
            } else {
                await look()
            }
            isScreenStale = false
            if let snap {
                lastSnap = snap
                gate.noteDomRefreshed()
            }
        }
        if let flow = await playGames(&turn) { return flow }

        if !isContinuous && progress.stalled(input.text) {
            summary = "Stopped after three turns without progress. Check the active window or give a more specific instruction."
            log(turn.step, .error, "No progress", summary)
            return .finish
        }
        return await askModel(&turn)
    }

    func finishCancelled(_ turn: Turn) -> Flow {
        summary = "Cancelled by user."
        log(turn.step, .runCancelled, "Run Cancelled", summary)
        return .finish
    }

    /// Switches to another task, keeping a separate checkpoint for each unfinished one.
    private func apply(_ change: Agenda.Change) async -> Flow? {
        botGame = nil
        let step = offset + stepsTaken
        func note(_ title: String, _ detail: String) { log(step, .statusUpdate, title, detail) }
        watchDom(cfg.domEventSteering)

        let takesBack = intent.takesBack, isRestoring = intent.isRestoring
        intent.takesBack = false
        intent.isRestoring = false
        /// The words that change the task were said just now.
        func abandonGoal(_ words: String, _ reason: Overturned.Reason) {
            takeBack(input.text, words, reason, saidAt: hub.speech.speaking == nil ? Date() : hub.speech.began)
        }

        var restored: Agenda.Paused?
        switch change {
        case .stop:
            acknowledgeStop()
            hub.requestCancel()
            summary = "Cancelled by user."
            return .finish
        case .dropPrevious, .dropOriginal:
            if !pending.isEmpty {
                let dropped = pending.remove(at: change == .dropOriginal ? 0 : pending.count - 1)
                note("Discarded paused task", dropped.input.text)
            }
            recoveryNote = "Continue the current task only. Check progress before acting."
            return .again
        case .discard, .finished:
            if success {
                memory.turns.append(SessionTurn(goal: input.text, summary: summary))
                memory.totalTurns += 1
                executor.memory.appendSessionTurn(goal: input.text, summary: summary)
                note("Interruption completed", summary)
                status.update { $0.publishReply(summary) }
                intent.effects = []
                intent.overturned = nil
                intent.correctedGoal = nil
            } else {
                note("Discarded current task", input.text)
                abandonGoal("", .abandoned)
            }
            guard let old = pending.popLast() else {
                summary = "Discarded the current task."
                return .finish
            }
            restored = old
        case .interrupt(let next):
            note("Paused task", input.text)
            for effect in intent.overturned?.effects ?? [] {
                memory.noteAction("\(effect.text) [for a request the user corrected; undo it when resuming]")
            }
            pending.append(Agenda.Paused(
                input: input, prefix: committedPrefix, actions: memory.actions, lastResult: lastReport,
                window: lastSnap?.window, verify: needsVisualVerify, passes: verifyPasses, round: round))
            // Keep at most 2 paused tasks so stale 4-minute-old goals never resurface
            if pending.count > 2 { pending.removeFirst() }
            intent.effects = []
            intent.overturned = nil
            intent.correctedGoal = nil
            input = next
        case .replace(let next):
            note("Replaced task", input.text)
            if takesBack && !isRestoring {
                abandonGoal(next.text, .corrected)
            } else if intent.effects.contains(where: { $0.changesContent && !$0.isFinished }) {
                abandonGoal(next.text, .abandoned)
            } else {
                intent.effects = []
                intent.correctedGoal = nil
            }
            input = next
        }

        pendingImages = []
        hasVerificationFrame = false
        checkPassed = false
        parseFailures = 0
        remindedRenderer = false
        progress = Progress()
        lastToolSignature = ""
        repeatCount = 0
        handoffPacket = nil
        needsSession = true
        providerTurnsInSession = 0
        precompactLaunched = false
        success = false
        summary = ""
        if let old = restored {
            input = old.input
            committedPrefix = old.prefix
            memory.actions = old.actions
            lastReport = old.lastResult
            needsVisualVerify = old.verify
            verifyPasses = old.passes
            round = max(old.round - 1, 0)
            note("Resuming task", input.text)
            let windowNote = await refocus(old.window)
            let done = ScreenContent.wrap(memory.actions.joined(separator: "\n"))
            recoveryNote = "[RESUMED TASK] \(windowNote) Check the current window and restore the right app/tab before acting. Continue unfinished work only. Never repeat completed actions or use old element IDs. Recent progress:\n\(done)"
            if lastReport.isEmpty { lastReport = memory.actions.joined(separator: "\n") }
        } else {
            note("New active task", input.text)
            round = 0
            needsVisualVerify = false
            verifyPasses = 0
            committedPrefix = ""
            memory.actions = []
            lastReport = ""
            recoveryNote = ""
        }
        traces.updateGoal(runId, input.text)
        status.update {
            $0.goal = input.text
            $0.activity = .reading
            $0.actionFlash = nil
            $0.thinkingText = ""
            $0.toolText = ""
            $0.statusText = "\(input.text) · \(pending.count) paused"
        }
        if let hwnd = pinnedHwnd {
            lastSnap = await untilStopped { [desktop] in try await desktop.snapshotWindow(hwnd, 90) }
        } else if lastReport.isEmpty && earlyLaunch() != nil {
            lastSnap = nil
        } else {
            lastSnap = await look()
        }
        return isStopped ? .again : nil
    }

    /// Brings the window of a resumed task back, if it is still the same one.
    private func refocus(_ window: WindowInfo?) async -> String {
        // Never auto-refocus Eva's own companion window when resuming a task!
        guard let window, !isSelfWindow(window) else { return "" }
        // Check identity before restoring focus. A handle may have been recycled.
        if pinnedHwnd == nil && window.hwnd != 0 && !window.processName.isEmpty,
           let windows = await untilStopped({ [desktop] in try await desktop.listWindows() }),
           windows.contains(where: {
               $0.hwnd == window.hwnd && $0.processName == window.processName && $0.title == window.title
           }), !isStopped {
            try? await offload { [executor] in try executor.focusHwnd(window.hwnd) }
        }
        if window.title.isEmpty && window.processName.isEmpty { return "" }
        return "Previously active window: \(window.title) (\(window.processName))."
    }

    // MARK: - Context rollover

    /// Background watermarked pre-compaction + standby session pre-warm at 70% of the rollover
    /// budget (turn 7 of 10). Runs concurrently on an isolated sidecar session so turns 8-10
    /// execute with ZERO interruption, and Turn 10 swaps in the compressed memory + verbatim
    /// delta turns with 0ms stall!
    private func precompactInBackground() {
        guard usedProvider, !precompactLaunched,
              (precompactTriggerTurn..<maxAcpTurnsBeforeRollover).contains(providerTurnsInSession)
        else { return }
        precompactLaunched = true
        // Pre-warm the NEXT standby session so the rollover skips ~1.2s session/new!
        warmUp()
        guard let digest = memory.precompactionInput(activeGoal: input.text) else { return }
        Task { [providers, cfg, memory, precompacted] in
            let start = ContinuousClock.now
            let reply = try? await providers.compactContext(
                cfg.provider, byok: cfg.api(), model: cfg.model, systemPrompt: compactionPrompt(), prompt: digest)
            guard let text = reply?.trimmed(), !text.isEmpty, text.utf8.count <= 1400 else { return }
            let ready = CompactedMemory(
                summary: text, coveredTurns: memory.totalTurns, coveredActions: memory.totalActions,
                elapsedMs: elapsedMs(since: start))
            precompacted.with { $0 = ready }
        }
    }

    func takePrecompacted() -> CompactedMemory? {
        precompacted.with { slot in
            defer { slot = nil }
            return slot
        }
    }

    /// Rolls over the provider session every 10 turns so turn #100 stays just as fast (~2s) as turn #1.
    /// Never waits for the background pre-compaction: swaps it in only if it is ready.
    private func rollOver(_ turn: Turn) {
        if providerTurnsInSession < maxAcpTurnsBeforeRollover { return }
        needsSession = true
        providerTurnsInSession = 0
        precompactLaunched = false
        if let ready = takePrecompacted() {
            log(turn.step, .contextHandoff, "Pre-compacted context swapped (0ms stall)",
                "Swapped pre-compacted summary (0ms main-loop stall · background \(ready.elapsedMs)ms · covered \(ready.coveredTurns) turns, \(ready.coveredActions) actions)")
            memory.compacted = ready
        }
    }

    // MARK: - Speech

    /// Merges what the user said since the last turn, and the latest 2 DOM changes.
    private func drainSpeech(_ turn: inout Turn) async -> Flow? {
        if listen(&turn) == .overturned { return .again }
        // Wait locally for a missing object instead of sending an incomplete drawing
        // prompt and burning model turns inspecting an unchanged window.
        while [.voiceFinal, .voicePartial].contains(input.source) && Agenda.unfinishedRequest(input.text) {
            status.update { $0.activity = .watching }
            switch await waitForWords(3000, &turn) {
            case .overturned: return .again
            case .added: continue
            case .same: break
            }
            if isStopped { return .again }
            break
        }
        let changes = turn.screenChanges
        turn.screenChanges = []
        for ev in changes where ev.source != .domChange { applySteer(ev, &turn) }
        for ev in changes.filter({ $0.source == .domChange }).suffix(2) { applySteer(ev, &turn) }
        return nil
    }

    // MARK: - End

    private func finish() -> AgentRunOutcome {
        let isCancelled = isStopped
        if summary.isEmpty {
            summary = isCancelled ? "Cancelled by user." : "Reached max steps (\(cfg.maxSteps))."
        }
        // The action cue fades independently, even for tasks shorter than one frame.
        watchDom(false)

        let totalMs = runMs
        if success && checkPassed && verificationState == .executed { verificationState = .verified }
        metrics {
            $0.executionMs = execTotalMs
            if verifyTotalMs > 0 { $0.verificationMs = verifyTotalMs }
            $0.modelCalls += modelCalls
            $0.localActions += localActions
            $0.streamedActions += streamedActions
            $0.screenshotBytes += screenshotBytes
            $0.staleRejected += gate.stats.staleRejected
            $0.duplicateRejected += gate.stats.duplicateRejected
            $0.startedBeforeSpeechEnd = $0.startedBeforeSpeechEnd || startedBeforeSpeechEnd
            $0.verificationState = verificationState
        }
        traces.finishRun(runId, success: success, summary: summary)
        status.update {
            $0.running = false
            $0.offlineRetry = nil
            $0.activity = .idle
            if !success { $0.actionFlash = nil }
            $0.publishReply(summary)
            $0.statusText = success ? "Done (\(totalMs)ms): \(summary)" : summary
        }

        let hasTurn = !input.text.trimmed().isEmpty && !summary.trimmed().isEmpty
        // Persist a compact turn record to session-log.md for 1M+ token recall via memory_search!
        if hasTurn && !isCancelled { executor.memory.appendSessionTurn(goal: input.text, summary: summary) }

        // Publish only after both status and total duration are committed, so a
        // local task shorter than a UI frame cannot leave the UI showing Running.
        log(offset + stepsTaken, .statusUpdate, "Ready", ms: totalMs)

        if providerBlocked { usedProvider = false }
        // Pre-warm the NEXT standby session in the background so the next command has 0ms setup!
        if usedProvider { warmUp() }
        // Promote any background pre-compaction that completed before the run ended so the NEXT
        // utterance in this continuous session inherits it immediately!
        if let ready = takePrecompacted() { memory.compacted = ready }
        if hasTurn && !isPlaceholderDone(summary) {
            memory.turns.append(SessionTurn(goal: input.text, summary: summary))
            memory.totalTurns += 1
            memory.turns = memory.turns.suffix(14)
        }
        // A stopped task is not continued, so what it left behind is only in the way.
        if isCancelled && intent.effects.contains(where: \.changesContent) {
            takeBack(input.text, "", .abandoned, saidAt: Date())
        }
        return AgentRunOutcome(
            runId: runId, latestInput: input, usedProvider: usedProvider,
            providerTurnsInSession: providerTurnsInSession, modelSignature: modelSignature, modelLabel: modelLabel,
            history: memory.turns, totalHistoryTurns: memory.totalTurns, compacted: memory.compacted,
            recentActions: memory.actions, success: success, summary: summary, stepsTaken: stepsTaken,
            pendingTasks: isCancelled ? [] : pending, cancelEpoch: cancelEpoch,
            taskRecord: isCancelled ? nil : taskRecord, totalMs: totalMs,
            effects: intent.effects, leftover: intent.overturned?.leavesContent == true ? intent.overturned : nil)
    }
}
