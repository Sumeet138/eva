// What a turn can do without the model: number badges, status questions, launches, clicks and small games.

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

extension SendAuthVerdict {
    /// The debug form, which the trace shows.
    fileprivate var debugText: String {
        func quote(_ s: String) -> String { JSONValue.string(s).jsonString }
        return switch self {
        case .authorized(let text, let target):
            "Authorized { draft_text: \(quote(text)), target_identity: \(quote(target)) }"
        case .noDraftBound: "NoDraftBound"
        case .heldByUser: "HeldByUser"
        case .targetInvalidated(let expected, let actual):
            "TargetInvalidated { expected: \(quote(expected)), actual: \(quote(actual)) }"
        case .missingTargetBinding: "MissingTargetBinding"
        }
    }
}

extension HarnessRun {
    // MARK: Running a tool

    /// Starts a tool in its own task. All desktop input goes through `ToolExecutor`. Only `runTool` calls this.
    func startTool(
        _ tool: String, _ args: JSONValue, observeAfter: Bool, _ permit: ActionPermit
    ) -> Job<ExecutedAction> {
        bell.start { [executor, hub, cfg, lastSnap] in
            if hub.isCancelled { throw CancellationError() }
            var executor = executor
            executor.input.permit = permit
            return try await executor.executeObserved(
                tool, args, lastSnap: lastSnap, cfg: cfg, observeAfter: observeAfter, cancelHub: hub)
        }
    }

    /// The result of `job`, or `nil` once Stop fired. The job is over in both cases.
    func result<T>(of job: Job<T>) async -> Result<T, Error>? {
        while true {
            if isStopped {
                await halt(job)
                return nil
            }
            if let result = job.result { return result }
            await bell.wait()
        }
    }

    // MARK: Local commands

    func actLocally(_ turn: inout Turn, _ launch: (input: SteerEvent, action: LocalLaunch)?) async -> Flow? {
        planLocally(&turn)
        if input.isFinal, let command = parseNumberCommand(input.text, overlayActive: executor.numbers.isActive) {
            return await runNumberCommand(command, &turn)
        }
        let decision = Controller.decide(input, lastSnap, executor.apps)
        if let flow = await answer(decision, &turn) { return flow }

        // The launch heard first still counts when the user only added words to it.
        let started = launch.flatMap { input.extends($0.input) ? $0.action : nil }
        let direct = started ?? directAction(decision)
        if !modelReady && (direct != nil || Bot.requested(input.text) || TicTacToe.requested(input.text)),
           let flow = await checkReadiness(turn, warmUpAfter: direct != nil) { return flow }
        guard let direct else { return nil }
        return await runLocally(direct, &turn, hasMore: started != nil || direct.hasTrailingClause)
    }

    private func directAction(_ decision: ControllerDecision) -> LocalLaunch? {
        if !cfg.controllerObservationMode,
           case .executeLocal(let tool, let args, let hasTrailingClause, _, _) = decision {
            return LocalLaunch(tool: tool, args: args, hasTrailingClause: hasTrailingClause)
        }
        if let launch = earlyLaunch() { return launch }
        guard let snap = lastSnap else { return nil }
        if let found = Local.pointOut(input.text, snap) { return found }
        if let (tool, args) = Local.playback(input.text, snap) {
            return LocalLaunch(tool: tool, args: args, hasTrailingClause: false)
        }
        return input.isFinal ? Local.clickVisibleButton(input.text, snap) : nil
    }

    /// EVA3 §3.3: zero-LLM `"Show numbers"` / `"Hide numbers"` / `"Click number 7"` fast path (<20 ms).
    /// Malformed or out-of-range numbers cancel cleanly.
    private func runNumberCommand(_ command: NumberVoiceCommand, _ turn: inout Turn) async -> Flow {
        let tool: String
        var args: JSONValue = [:]
        switch command {
        case .show: tool = "show_numbers"
        case .hide: tool = "hide_numbers"
        case .click(let n): (tool, args) = ("click_number", ["number": .int(Int64(n))])
        case .invalid:
            _ = await runTool(PlannedStep(tool: "hide_numbers", args: args), observeAfter: false, &turn)
            success = false
            summary = "Cancelled number selection (number out of range 1..48)."
            log(turn.step, .localDecision, "Cancelled invalid number command", summary)
            return .finish
        }
        let target = target(of: tool, args)
        if !(await confirm(PlannedStep(tool: tool, args: args), target, step: turn.step)) {
            return isStopped ? finishCancelled(turn) : .finish
        }
        if await settle(&turn) == .overturned { return .again }
        localActions += 1
        status.update { $0.beginTool(tool, args) }
        switch await runTool(PlannedStep(tool: tool, args: args), observeAfter: tool == "click_number", &turn) {
        case .stopped: return finishCancelled(turn)
        case .overturned, .heard: return .again
        case .done(.success(let action)):
            execTotalMs += action.durationMs
            if let snap = action.newSnapshot { harness.recordSnapshotVisit(snap) }
            success = true
            summary = action.summary
            log(turn.step, .localDecision, "Local number · \(tool)", action.output, ms: action.durationMs)
        case .done(.failure(let error)):
            success = false
            summary = errorText(error)
            log(turn.step, .error, "Local number failed · \(tool)", summary)
        }
        return .finish
    }

    /// GS1-inspired deterministic controller: handles status queries ("What's left?"), filler prep,
    /// missing-composer targeted escalation, and consequential auth checks before touching the cloud planner!
    private func answer(_ decision: ControllerDecision, _ turn: inout Turn) async -> Flow? {
        let step = turn.step
        switch decision {
        case .stop:
            hub.requestCancel()
            releaseInputs()
            summary = "Cancelled by user."
            return .finish
        case .answerStatus:
            success = true
            summary = taskRecord.statusReport()
            log(step, .localDecision, "Status report", summary)
            return .finish
        case .hold(let reason):
            if !input.isFinal {
                // "Actually…": the rest of the sentence tells what to do.
                _ = await settle(&turn)
                if !isStopped { round = max(round - 1, 0) }
                return .again
            }
            // "Actually, search there" asks for something, "wait, don't send it" does not.
            if asksAfterHold(input.text) { return nil }
            taskRecord.holdOutgoingDraft()
            hub.setPaused(true)
            log(step, .localDecision, "Holding pending actions", reason)
            success = true
            summary = "Paused and held pending actions. \(taskRecord.statusReport())"
            return .finish
        case .requireAuthorization(let verb, _, let reason):
            let verdict = taskRecord.authorizeStandaloneSend(
                currentHwnd: lastSnap?.window.hwnd ?? 0, currentEntity: lastSnap?.window.title)
            log(step, .localDecision, "Consequential gate: \(verb)", "\(reason) Verdict: \(verdict.debugText)")
            guard case .targetInvalidated(let expected, let actual) = verdict else { return nil }
            success = false
            summary = "Stopped before sending: active conversation changed from '\(expected)' to '\(actual)'. Confirm the right chat first."
            verificationState = .blocked
            return .finish
        case .gatherEvidence(.targetedUia(let roles, let nameHint, let reason), _):
            log(step, .localDecision, "Targeted UIA escalation", reason)
            let hwnd = lastSnap?.window.hwnd ?? 0
            let found = await untilStopped { [desktop] in try await desktop.queryControls(hwnd, roles, nameHint, 16) }
            guard let found, var snap = lastSnap else { return nil }
            for node in found where !snap.nodes.contains(where: { $0.rect == node.rect && $0.role == node.role }) {
                snap.nodes.append(node)
            }
            lastSnap = snap
            gate.noteDomRefreshed()
            return nil
        default:
            return nil
        }
    }

    // MARK: Readiness

    /// Scoped readiness cache with single-flight coalescing (EVA2.md §1): reuses verified session readiness in
    /// 0ms. When unknown, holds desktop actions until the live probe succeeds, and tells network trouble from
    /// provider trouble.
    private func checkReadiness(_ turn: Turn, warmUpAfter: Bool) async -> Flow? {
        let start = ContinuousClock.now
        let boot = providers.isCliWarm(cfg.provider) ? nil : ProviderEngine.cliStartupLabel(cfg.provider)
        status.update {
            if let boot {
                $0.activity = .startingCli
                $0.statusText = boot
                $0.thinkingText = "First-time CLI startup · \(boot)"
            } else {
                $0.thinkingText = "Checking \(modelLabel)…"
            }
        }
        let job = bell.start { [providers, cfg, readinessTtl] in
            try await providers.ensureReady(
                cfg.provider, byok: cfg.api(), model: cfg.model, effort: cfg.reasoningEffort, ttl: readinessTtl,
                validateReply: isReadyReply)
        }
        switch await result(of: job) {
        case nil:
            providers.cancelInflight(cfg.provider)
            summary = "Cancelled by user."
            return .finish
        case .success(let (latency, cached))?:
            let ms = cached ? latency : elapsedMs(since: start)
            metrics { $0.readinessMs = $0.readinessMs ?? ms }
            log(turn.step, .readinessCheck,
                cached ? "Model ready (cached)" : boot != nil ? "CLI cold start & model ready" : "Model ready",
                boot.map { "\(modelLabel) (\($0) finished in \(ms)ms)" } ?? modelLabel, ms: ms)
            needsSession = true
            modelReady = true
            status.update { $0.thinkingText = "" }
            // Overlap session warm-up with a local app/URL launch so Step 2 hits a pre-warmed standby thread!
            if warmUpAfter { warmUp() }
            // The check took time: look again, and hear what the user said meanwhile.
            if !cached && (lastSnap != nil || hasEvents()) {
                if lastSnap != nil {
                    lastSnap = await look()
                    gate.noteDomRefreshed()
                }
                round = max(round - 1, 0)
                return .again
            }
            return nil
        case .failure(let error)?:
            let (net, diagnosis, message) = await diagnose(errorText(error))
            status.update { $0.setNetwork(net) }
            if await retryOffline(diagnosis, turn) { return .again }
            summary = message
            log(turn.step, .error, "Model unavailable", summary, ms: elapsedMs(since: start))
            return .finish
        }
    }

    func diagnose(_ error: String) async -> (net: NetworkSnapshot, FailureDiagnosis, message: String) {
        let net = await untilStopped { [harness, providers, cfg] in
            await harness.networkHealth(providers, cfg, force: true)
        } ?? providers.networkMonitor.snapshot()
        let (diagnosis, message) = diagnoseProviderError(
            error, modelLabel: modelLabel, providerName: cfg.provider.displayName, net: net)
        return (net, diagnosis, message)
    }

    /// Only restarts an untouched first turn. Planning then starts over to drain new speech and rebuild the
    /// request, never to replay a committed tool.
    func retryOffline(_ diagnosis: FailureDiagnosis, _ turn: Turn) async -> Bool {
        guard cfg.networkHealthMonitoring, shouldRetryInitialTurn(
            diagnosis, attempts: offlineAttempts, round: round, dispatched: localActions + streamedActions)
        else { return false }
        offlineAttempts += 1
        providers.invalidateReadiness(cfg.provider)
        modelReady = false
        let label = "Offline - retrying \(offlineAttempts)/3"
        status.update {
            $0.networkPrompt = label
            $0.offlineRetry = label
            $0.statusText = label
            $0.thinkingText = label
        }
        log(turn.step, .statusUpdate, "Offline retry", label)
        await pause(1000 << (offlineAttempts - 1))
        status.update {
            $0.offlineRetry = nil
            $0.networkPrompt = nil
        }
        if pinnedHwnd == nil { lastSnap = nil }
        round -= 1
        return true
    }

    // MARK: Local action

    private func runLocally(_ launch: LocalLaunch, _ turn: inout Turn, hasMore: Bool) async -> Flow? {
        let (tool, args) = (launch.tool, launch.args)
        let step = turn.step, wasSettled = isSettled
        // The planner path asks the user first.
        if target(of: tool, args).isConsequential { return nil }
        if !isHarmless(tool, args) {
            let heard = await settle(&turn)
            if heard != .same || !wasSettled {
                // Decide again, now with the whole sentence.
                round = max(round - 1, 0)
                return .again
            }
        }
        let key = ActionKey(runId: runId, planRevision: gate.nextPlanRevision(), seq: 1)
        let verdict = gate.checkAndCommit(DispatchCheck(
            key: key,
            actionCancelGeneration: cancelEpoch, currentCancelGeneration: hub.cancelEpoch,
            actionDomGeneration: gate.domGeneration, providerReady: modelReady, tool: tool, args: args,
            boundWindow: nil, currentWindow: nil, consequentialAuthorized: false))
        if verdict != .allow { return .again }

        if !firstDispatchRecorded {
            if !input.isFinal { startedBeforeSpeechEnd = true }
            recordFirstDispatch()
            metrics { $0.startedBeforeSpeechEnd = $0.startedBeforeSpeechEnd || startedBeforeSpeechEnd }
        }
        localActions += 1
        status.update {
            $0.beginTool(tool, args)
            $0.logTool("local · \(tool)")
        }
        logTool(step, .toolCall, "Local · \(tool)", tool, args)
        // Scrolling hits open popups and menus better with a snapshot, but must stay instant: wait 110ms at most.
        if tool == "scroll" && lastSnap == nil {
            let job = bell.start { [desktop] in try await desktop.snapshotForeground(60) }
            let deadline = ContinuousClock.now + .milliseconds(110)
            let timer = bell.ring(after: .milliseconds(110))
            while job.result == nil && .now < deadline && !isStopped { await bell.wait() }
            timer.cancel()
            job.cancel()
            lastSnap = try? job.result?.get()
        }

        // Standalone local mini-actions (scroll, pause/play, hotkey, direct click with no trailing clause) don't
        // need a 400-700ms post-action capture. The user can stop or redirect even a 1.2s app launch.
        switch await runTool(PlannedStep(tool: tool, args: args), observeAfter: hasMore, &turn) {
        case .stopped:
            summary = "Cancelled by user."
            return .finish
        case .overturned, .heard:
            return .again
        case .done(.success(let action)):
            if turn.steered != nil { taskRecord.ingestUtterance(input) }
            return await noteLocalResult(action, tool, &turn, hasMore: hasMore || turn.steered != nil)
        case .done(.failure(let error)):
            status.update { $0.actionFlash = nil }
            log(step, .error, "Local action failed", errorText(error))
            recoveryNote = "\(tool) failed: \(errorText(error))"
            lastSnap = await look()
            if lastSnap != nil { gate.noteDomRefreshed() }
            return nil
        }
    }

    private func noteLocalResult(
        _ action: ExecutedAction, _ tool: String, _ turn: inout Turn, hasMore: Bool
    ) async -> Flow? {
        let step = turn.step
        execTotalMs += action.durationMs
        recordFirstEffect()
        taskRecord.recordEffect(step: step, tool: tool, summary: action.summary, state: .executed)
        let entry = "\(action.summary) (\(action.durationMs)ms)"
        status.update {
            $0.toolText = entry
            if !$0.toolHistory.isEmpty { $0.toolHistory[$0.toolHistory.count - 1] = entry }
        }
        log(step, .toolResult, action.summary, action.output, ms: action.durationMs)
        memory.noteAction("\(action.summary): \(action.output.scalarPrefix(120))")
        lastReport = action.output
        checkPassed = false
        if let snap = action.newSnapshot {
            harness.recordSnapshotVisit(snap)
            gate.noteDomRefreshed()
        }
        lastSnap = action.newSnapshot
        if isStopped || action.abortedByUser {
            releaseInputs()
            summary = "Cancelled by user."
            return .finish
        }
        var isRedirected = hasMore
        switch listen(&turn) {
        case .same: break
        case .overturned: return .again
        case .added:
            taskRecord.ingestUtterance(input)
            isRedirected = true
        }
        if isRedirected {
            if lastSnap == nil {
                lastSnap = await look()
                if lastSnap != nil { gate.noteDomRefreshed() }
            }
            return .again
        }
        success = true
        summary = lastReport
        lastReport = ""
        if !pending.isEmpty {
            transition = .finished
            return .again
        }
        log(step, .runCompleted, "Done", summary, ms: runMs)
        return .finish
    }

    // MARK: Games

    func playGames(_ turn: inout Turn) async -> Flow? {
        planLocally(&turn)
        if input.isFinal && pinnedHwnd == nil && TicTacToe.requested(input.text), let snap = lastSnap,
           TicTacToe.isTicTacToeWindow(snap), let flow = await playTicTacToe(snap.window.hwnd, &turn) { return flow }
        // Route verified computer games before screenshot capture or provider startup.
        guard input.isFinal && pinnedHwnd == nil && Bot.requested(input.text) else {
            botGame = nil
            return nil
        }
        return await playComputerChess(&turn)
    }

    private var gameCursor: CursorAnimator? { cfg.animateCursor ? executor.cursor : nil }

    /// Near-instant local Google Tic-Tac-Toe player (0 LLM calls per move, ~2s full game!)
    private func playTicTacToe(_ hwnd: Int, _ turn: inout Turn) async -> Flow? {
        if await settle(&turn) == .overturned { return .again }
        let permit = permit(PlannedStep(tool: "click"))
        var input = executor.input
        input.permit = permit
        let job = bell.start { [hub, status, traces, runId, step = turn.step, input, cursor = gameCursor, rawFrame = desktop.rawFrame] in
            await TicTacToe.play(hwnd, hub, cursor, input: input, capture: rawFrame) { ply, cell, at in
                let args: JSONValue = [
                    "square": .string(cell), "x": .int(Int64(at.x)), "y": .int(Int64(at.y)), "ply": .int(Int64(ply)),
                ]
                status.update { $0.beginTool("tictactoe_move", args) }
                traces.pushEvent(runId, TraceEvent(step: step, kind: .toolCall, title: "Local · Tic-Tac-Toe \(cell)", content: "")
                    .withTool("click", args: args))
            }
        }
        let played: TicTacToe.RunResult?
        switch await follow(job, permit, &turn) {
        case .done(let result): played = (try? result.get()) ?? nil
        case .overturned, .heard: return .again
        case .stopped: return finishCancelled(turn)
        }
        guard let played else { return nil }
        execTotalMs += played.elapsedMs
        localActions += played.movesPlayed.count
        success = played.won
        summary = played.summary
        log(turn.step, .runCompleted, success ? "Done" : "Stopped", summary, ms: played.elapsedMs)
        if success && !pending.isEmpty {
            transition = .finished
            return .again
        }
        return .finish
    }

    private func playComputerChess(_ turn: inout Turn) async -> Flow? {
        if botGame == nil {
            // The normal 90-node budget reserves 40 slots for inputs and controls,
            // which can silently drop the newest moves even when Resign is visible.
            if lastSnap.map(isChessSnap) == true { lastSnap = await look(240) }
            if let snap = lastSnap {
                botGame = await untilStopped { [desktop] in await Bot.Game(snap, desktop) } ?? nil
            }
        }
        guard let game = botGame else { return nil }
        let step = turn.step
        watchDom(false)
        let begin = ContinuousClock.now
        let move = game.next()
        let label = move.map(game.label) ?? "Awaiting opponent"
        let args: JSONValue = [
            "move": .string(label), "ply": .int(Int64(game.moves.count)),
            "search_ms": .int(Int64(elapsedMs(since: begin))),
        ]
        status.update {
            $0.beginTool("computer_chess", args)
            $0.statusText = "Computer chess · \(label)"
        }
        logTool(step, .toolCall, "Local · \(label)", "computer_chess", args)

        let permit = permit(PlannedStep(tool: "click"))
        var guarded = executor.input
        guarded.permit = permit
        let job = bell.start { [desktop, guarded, cursor = gameCursor] in
            try await game.play(move, desktop, guarded, cursor)
        }
        let ran = await follow(job, permit, &turn, endsOnSpeech: true)
        let ms = elapsedMs(since: begin)
        switch ran {
        case .stopped:
            summary = "Cancelled by user."
            return .finish
        case .overturned, .heard:
            botGame = nil
            lastSnap = nil
            watchDom(cfg.domEventSteering)
            return .again
        case .done(.failure(let error)):
            summary = errorText(error)
            log(step, .error, "Stopped computer game", summary, ms: ms)
            return .finish
        case .done(.success(let (snapshot, won))):
            lastReport = "Recorded \(label). Latest moves: \(game.moves.suffix(6).joined(separator: " "))"
            log(step, .toolResult, "Checked computer board", lastReport, ms: ms)
            lastSnap = snapshot
            guard let won else { return .again }
            success = won
            // The mate was read from the board.
            checkPassed = won
            summary = won
                ? "Checkmate verified after \(label)." : "Game ended without a verified checkmate by our side."
            if won && !pending.isEmpty {
                transition = .finished
                return .again
            }
            log(step, won ? .runCompleted : .error, "Computer game ended", summary)
            return .finish
        }
    }
}

func errorText(_ error: Error) -> String { (error as? EvaError)?.message ?? error.localizedDescription }

/// Whether a sentence that starts with "wait" or "actually" goes on with something to do.
func asksAfterHold(_ text: String) -> Bool {
    var words = TypingIntent.words(text)[...]
    while let first = words.first,
          ["wait", "actually", "hold", "on", "up", "a", "second", "no", "please", "okay", "ok", "so"].contains(first) {
        words = words.dropFirst()
    }
    guard let first = words.first else { return false }
    return !["don", "dont", "not", "stop", "do", "never"].contains(first) || (first == "do" && words.dropFirst().first != "not")
}
