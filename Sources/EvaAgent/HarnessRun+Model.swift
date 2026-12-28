// One model turn: the attached picture, the prompt, and the wait for the reply.

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

/// Reads the reply while it streams: shows the plan and collects complete actions.
private final class ReplyStream: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private var parser = StreamingActionParser()
    private var actions: [StreamedAction] = []
    private var sawOutput = false
    private var sawCommand = false
    private var isClosed = false

    private let isParsing: Bool
    private let status: LiveStatusStore
    private let onFirst: (_ milestone: WritableKeyPath<RunMetrics, UInt64?>) -> Void
    private let bell: Bell

    init(
        parsingActions: Bool, _ status: LiveStatusStore, _ bell: Bell,
        onFirst: @escaping (WritableKeyPath<RunMetrics, UInt64?>) -> Void
    ) {
        isParsing = parsingActions
        self.status = status
        self.bell = bell
        self.onFirst = onFirst
    }

    /// Called in order, on a background thread.
    func receive(_ delta: TurnDelta) {
        lock.lock()
        defer { lock.unlock() }
        if isClosed { return }
        status.update { if $0.activity == .startingCli { $0.activity = .thinking } }
        guard case .text(let chunk) = delta else { return }
        if !sawOutput && !chunk.trimmed().isEmpty {
            sawOutput = true
            onFirst(\.firstOutputMs)
        }
        if text.utf8.count <= 4096 {
            text += chunk
            if let plan = publicPlan(text) { status.update { $0.thinkingText = plan } }
        }
        guard isParsing, !parser.hasFailed else { return }
        for event in parser.pushChunk(chunk) {
            switch event {
            case .thought(let thought): status.update { $0.thinkingText = thought }
            case .action(let action):
                if !sawCommand {
                    sawCommand = true
                    onFirst(\.firstValidCommandMs)
                }
                actions.append(action)
                bell.ring()
            default: break
            }
        }
    }

    func nextAction() -> StreamedAction? { lock.withLock { actions.isEmpty ? nil : actions.removeFirst() } }

    /// Nothing that arrives later changes the status.
    func close() { lock.withLock { isClosed = true } }
}

extension HarnessRun {
    // MARK: Vision

    private func capture(
        _ resolution: ScreenResolution, _ scope: ScreenshotScope, _ badges: [SomCandidate] = []
    ) async -> (screenshot: ScreenshotResult, badges: [SomCandidate])? {
        await untilStopped { [desktop] in try await offload { try desktop.screenshot(resolution, scope, badges) } }
    }

    /// Captures the 360p frame in which the model checks its own drawing. Returns the note that goes with it.
    func attachVerificationFrame(_ step: Int) async -> String? {
        status.update { $0.activity = .verifying }
        verifyPasses += 1
        needsVisualVerify = false
        executor.cursor?.hide()
        await pause(120)
        guard let shot = await capture(.p360, .window)?.screenshot else { return nil }
        let (pass, max) = (verifyPasses, maxVisualVerifyPasses)
        let kb = (shot.sizeBytes + 512) / 1024
        let (left, top, width, height) = (shot.origLeft, shot.origTop, shot.origWidth, shot.origHeight)
        let bounds = "x=\(left)..\(left + width), y=\(top)..\(top + height)"
        pendingImages = [ChatImage(mimeType: shot.mimeType, base64Data: shot.base64Data)]
        hasVerificationFrame = true
        harness.setStatusText("Step \(step) · Visual verify (\(pass)/\(max))")
        log(step, .statusUpdate, "Visual Verify (360p · \(pass)/\(max))",
            "Captured 360p verify frame (\(shot.imgWidth)x\(shot.imgHeight), \(kb)KB) — pass \(pass)/\(max)")
        return "[VISUAL VERIFY CHECKPOINT (PASS \(pass)/\(max)) — 360p FRAME (\(shot.imgWidth)x\(shot.imgHeight), \(kb)KB)]: Screen origin=(\(left),\(top)), original size=\(width)x\(height), VALID WINDOW BOUNDS \(bounds). Convert image pixel (ix,iy) to screen coords: x = \(left) + ix*\(width)/\(Swift.max(shot.imgWidth, 1)), y = \(top) + iy*\(height)/\(Swift.max(shot.imgHeight, 1)) (MUST stay strictly within \(bounds)!).\nClosely inspect the ACTUAL pixels in this fresh 360p screenshot! Check for:\n1) Wrong colors, unfilled white regions/window panes, white slivers/seams, or leaked bucket fills\n2) Missing details, crooked lines, occluded shapes behind opaque fills, or wrong labels\n3) Any unfinished part of the user's request (including 3D camera rotation/angle/framing in Blender)\nIf you spot ANY visible defect, fix ALL defects in ONE clean polish batch now using exact coordinates strictly inside \(bounds). ONLY reply with {\"done\":\"<verified summary>\"} once every requested detail and color visually matches!"
    }

    /// Skydive-style hybrid vision-DOM:
    /// - After a drawing batch, auto-captures a crisp 360p verification frame so the model inspects its own
    ///   artwork for seams/gaps/defects (coding-agent Build -> Verify -> Polish loop).
    /// - Otherwise attaches a fast 240p frame when the app has few controls (<= 8 interactive nodes, e.g.
    ///   Blender/Paint/games), is a visual canvas (Excalidraw, Figma, Miro, Tldraw, Canva), or on a Turn-1
    ///   spatial drawing/annotation request.
    private func attachVision(_ turn: inout Turn) async {
        if pendingImages.isEmpty && needsVisualVerify && verifyPasses < maxVisualVerifyPasses,
           let note = await attachVerificationFrame(turn.step) { turn.visionNote = "\(note)\n" }
        guard let snap = lastSnap else { return }
        let isPaint = snap.window.processName.equalsIgnoringASCIICase("mspaint.exe")
        if pendingImages.isEmpty && !isSelfProcess(snap.window.processName)
            && needsCanvasVision(snap, input.text, round) {
            let isPaintDrawing = isPaint && isDrawingRequest(input.text)
            let isChess = isChessSnap(snap)
            let resolution: ScreenResolution = isPaintDrawing || isChess ? .p360 : .p240
            // On Chess.com / Lichess, crop directly to the 8x8 square board so pieces
            // are 2x sharper at half the JPEG size (~12KB 360x360) for lightning-fast moves!
            let scope = chessBoardRect(snap).map {
                ScreenshotScope.region(left: $0.left, top: $0.top, width: $0.width, height: $0.height)
            } ?? .window
            if let shot = await capture(resolution, scope)?.screenshot {
                if isPaintDrawing { turn.paper = shot.blankPaper() }
                turn.visionNote = "[AUTO-VISION \(resolution.label) FRAME (\(shot.imgWidth)x\(shot.imgHeight), \((shot.sizeBytes + 512) / 1024)KB)]: Screen origin=(\(shot.origLeft),\(shot.origTop)), original size=\(shot.origWidth)x\(shot.origHeight). Convert image pixel (ix,iy) to screen coords: x = \(shot.origLeft) + ix*\(shot.origWidth)/\(max(shot.imgWidth, 1)), y = \(shot.origTop) + iy*\(shot.origHeight)/\(max(shot.imgHeight, 1)).\n"
                pendingImages.append(ChatImage(mimeType: shot.mimeType, base64Data: shot.base64Data))
            }
        }
        if let paper = turn.paper {
            turn.visionNote += "Blank Paint canvas: SCREEN pixels x=\(paper.left)..\(paper.right), y=\(paper.top)..\(paper.bottom). Center artwork at (\(paper.center.x),\(paper.center.y)). Leave a margin on all sides.\n"
        }
        if isPaint { turn.visionNote += paintPaletteHint(snap) ?? "" }
        turn.visionNote += chessBoardHint(snap) ?? ""
        turn.visionNote += blenderWorkspaceHint(snap) ?? ""
        turn.visionNote += excalidrawCanvasHint(snap) ?? ""
    }

    /// Anti-false-"not on screen" check: grabs ONE fast 360p Set-of-Mark screenshot and a deep 160-node scan, so
    /// the model looks before it claims that something is missing. True when there is something new to look at.
    func attachMissingClaimCheck(_ step: Int) async -> Bool {
        missingVisualChecks += 1
        if let deep = await look(160) { lastSnap = deep }
        guard let (shot, applied) = await capture(.p360, .window, lastSnap.map(buildSomCandidates) ?? []) else {
            return false
        }
        var legend = ""
        if !applied.isEmpty {
            if let snap = lastSnap { executor.numbers.set(snap.window.hwnd, applied) }
            legend = " \(formatSomLegend(applied))"
        }
        pendingImages = [ChatImage(mimeType: shot.mimeType, base64Data: shot.base64Data)]
        recoveryNote = "[VISUAL CHECK BEFORE CLAIMING MISSING]: You claimed a requested document or control was not on screen without checking the live pixels. Inspect this 360p screenshot (\(shot.imgWidth)x\(shot.imgHeight), origin=(\(shot.origLeft),\(shot.origTop)), orig=\(shot.origWidth)x\(shot.origHeight)) and the refreshed 160-node DOM\(legend). If the item IS visible on screen, click/download it now using its UIA id, Set-of-Mark number, or exact coordinates!"
        log(step, .localDecision, "Visual check before accepting 'not on screen'",
            "Attached 360p SoM screenshot (\((shot.sizeBytes + 512) / 1024)KB) + 160-node deep UIA refresh")
        return true
    }

    // MARK: Prompt

    /// Notes, recent tabs and earlier turns. Eva may have saved text from the screen in them.
    func memoryContext(maxChars: Int) -> String {
        let text = executor.memory.compactPromptContext(maxChars: maxChars, excludedApps: cfg.excludedApps)
        return text.isEmpty ? "" : ScreenContent.wrap(text) + "\n"
    }

    /// Builds the compact prompt for this step. Uses up the notes that are told only once.
    private func buildPrompt(_ turn: Turn) -> String {
        var prompt = ""
        if let packet = handoffPacket {
            handoffPacket = nil
            prompt += "\(packet)\n"
        }
        if round == 1 {
            prompt += "USER GOAL: \(input.text)\n"
        } else {
            prompt += "GOAL: \(input.text)\n"
            if !lastReport.isEmpty { prompt += "LAST RESULT:\n\(ScreenContent.wrap(lastReport))\n" }
        }
        let isFreshContext = round == 1 || needsSession
        if pinnedHwnd == nil && isFreshContext { prompt += memoryContext(maxChars: 1400) }
        if Local.locationQuery(input.text) != nil {
            prompt += "[LOCATE] Point out the requested file, control or text with annotate_screen. Use a visible UIA id, or inspect a screenshot and box the exact region if needed. Do not open or activate the target unless asked. If ambiguous, ask which one. Never claim to have highlighted an unseen target.\n"
        }
        if !pending.isEmpty {
            prompt += "[TASK STACK] Work only on the active goal. Earlier tasks are paused. Return done for this goal only and the runtime will resume them.\n"
        }
        if isFreshContext && switchedModel == nil {
            // Promote any completed background pre-compaction even if rollover was triggered
            // by a task transition or cross-turn continuation!
            if needsSession, let ready = takePrecompacted() { memory.compacted = ready }
            prompt += memory.promptBlock(includeActions: needsSession || turn.isContinuous)
        }
        if let prev = continuation, prev.success, input.extends(prev.latestInput) {
            prompt += "Already executed during this sentence: \(prev.summary). Continue from the current screen without repeating it.\n"
        }
        if !input.isFinal {
            prompt += "[LIVE PARTIAL SPEECH — USER IS STILL SPEAKING MID-SENTENCE]: Only clear, harmless prerequisites run now: open or focus a named app, page or tab, scroll, inspect. Steps that click, type, press keys or draw are held until the sentence is finished, and are dropped if it goes on differently, so plan them only if these words can already be the whole request. CRITICAL: NEVER type the user's spoken filler, narration, or meta-speech (e.g. 'You know what...', 'this is what I'm talking about', 'bro') into any search bar or text box! NEVER launch random apps or Google-search incomplete fragments! Do NOT call done until speech finishes.\n"
        }
        if turn.isContinuous {
            prompt += "[CONTINUOUS MODE — RUN FOREVER UNTIL USER SAYS STOP]: Do NOT call done! Keep the conversation/task going continuously. After sending a message or completing a turn, call wait({\"ms\":15000,\"until_change\":true}) so CV passively watches for the next reply/update (0 wasted turns, instant cancel when user says 'stop'), then respond again.\n"
        }
        prompt += taskRecord.toPromptBlock()
        prompt += correctionBlock()
        prompt += lensPrompt ?? ""
        lensPrompt = nil
        if !turn.steerNotes.isEmpty { prompt += turn.steerNotes.joined(separator: "\n") + "\n" }
        if !recoveryNote.isEmpty {
            prompt += recoveryNote.startsWith("[") ? "\(recoveryNote)\n" : "[RECOVERY]: \(recoveryNote)\n"
            recoveryNote = ""
        }
        prompt += turn.visionNote
        if let snap = lastSnap {
            if !snap.isExcludedWindow, let notes = appNotes.contextForApp(processName: snap.window.processName, windowTitle: snap.window.title) {
                prompt += "\(notes)\n"
            }
            prompt += "\nCURRENT SCREEN UIA DOM:\n"
            // The notice about an excluded window is ours, not text from the screen.
            let dom = snap.toCompactPrompt(maxNodes: 90)
            prompt += snap.isExcludedWindow ? dom : ScreenContent.wrap(dom) + "\n"
        }
        prompt += "\nReply with ONE JSON object for the next action (or {\"done\":\"<verified summary>\"} only after the action actually succeeded):"
        return prompt
    }

    /// Whether the goal is only about typing, clicking and selecting in a native form.
    private var isNativeForm: Bool {
        guard cfg.provider == .antigravity, pendingImages.isEmpty, let snap = lastSnap else { return false }
        let goal = input.text.asciiLowercased()
        func mentions(_ verbs: String...) -> Bool { verbs.contains { goal.containsText($0) } }
        return !snap.nodes.contains { $0.role == "doc" }
            && snap.nodes.contains { ["edit", "chk", "combo"].contains($0.role) }
            && mentions("type ", "click ", "toggle ", "select ")
            && !mentions("open ", "launch ", "switch ", "draw ", "paste ", "file ", "search ")
    }

    private func buildRequest(_ turn: inout Turn) -> TurnRequest {
        var prompt = buildPrompt(turn)
        let boot = providers.isCliWarm(cfg.provider) ? nil : ProviderEngine.cliStartupLabel(cfg.provider)
        // A canvas preview gives the planner context. Only a post-action check is verification.
        let activity: Activity = hasVerificationFrame ? .verifying : boot != nil ? .startingCli : .thinking
        // The model now compares a fresh picture with the request. This counts until the next action.
        if hasVerificationFrame && !pendingImages.isEmpty { checkPassed = true }
        hasVerificationFrame = false
        status.update {
            $0.activity = activity
            $0.actionFlash = nil
            $0.thinkingText = activity == .verifying
                ? "Checking the result against your request…"
                : boot.map { "First-time CLI startup · \($0)" } ?? "Planning the next step with \(modelLabel)…"
            $0.statusText = boot ?? "Step \(turn.step) · \(activity.name)"
        }

        turn.isPaintPlan = cfg.provider == .codex && isDrawingRequest(input.text)
            && lastSnap?.window.processName.equalsIgnoringASCIICase("mspaint.exe") == true
        turn.isPaintReview = turn.isPaintPlan && verifyPasses > 0 && !pendingImages.isEmpty
            && intent.overturned == nil
        if turn.isPaintReview {
            prompt = "Review only. Goal: \(input.text)\nExecuted: \(ScreenContent.wrap(lastReport))\n\(turn.visionNote.textLines().first ?? "")\nReturn one JSON object. Do not repeat the drawing."
        }
        let (model, isEscalated) = escalation.selectTurnModel(cfg.model, escalationModel: cfg.stuckEscalationModel)
        if isEscalated {
            log(turn.step, .statusUpdate, "Escalated 1 turn → \(model)",
                "Stuck streak detected; running one recovery turn on \(model) before returning to \(cfg.model).")
        }
        sawVisualOnLastTurn = !pendingImages.isEmpty
        let system = isNativeForm ? controlsPrompt() + untrustedContentRules
            : turn.isPaintReview ? paintReviewPrompt + untrustedContentRules
            : turn.isPaintPlan ? paintPlanPrompt + untrustedContentRules
            : ModelPromptProfile.forModel(cfg.provider, model: model, effort: cfg.reasoningEffort)
                .buildSystemPrompt(systemPrompt())
        let request = TurnRequest(
            systemPrompt: system, prompt: prompt, images: pendingImages, model: model, effort: cfg.reasoningEffort,
            newSession: needsSession || isEscalated)
        pendingImages = []
        needsSession = isEscalated
        return request
    }

    // MARK: Asking

    /// How the wait for the model ended.
    private enum Reply {
        case answer(Result<TurnResponse, Error>)
        /// Stop, or another task.
        case interrupted
        /// The goal changed so much that the turn has to start over.
        case outdated
    }

    func askModel(_ turn: inout Turn) async -> Flow {
        await attachVision(&turn)
        if isStopped {
            acknowledgeStop()
            return finishCancelled(turn)
        }
        let request = buildRequest(&turn)
        usedProvider = true
        providerTurnsInSession += 1
        modelCalls += 1
        turn.planRevision = gate.nextPlanRevision()
        turn.plannedFor = input
        turn.planRevised = false
        turn.steered = nil
        turn.isFromElsewhere = false
        // EVA3 §3.4: Speculatively score the top pressable candidate while the planner streams
        // so matching non-risky clicks clear the gate with 0ms extra analysis.
        turn.firstPress = lastSnap.flatMap { guessFirstPress(input.text, $0) }
        let isVerifying = status.current.activity == .verifying

        let start = ContinuousClock.now
        let reply = await waitForReply(request, &turn, start)
        if transition != nil { return .again }
        if isStopped { return finishCancelled(turn) }

        switch reply {
        case .outdated:
            // The reports of a turn that is thrown away still tell what was done.
            if !turn.streamedReports.isEmpty { lastReport = turn.streamedReports.joined(separator: "\n") }
            if let goal = turn.steered, intent.overturned == nil {
                recoveryNote = "User updated goal mid-flight to: \"\(goal.text)\". Act immediately on this updated goal."
            }
            return .again
        case .interrupted:
            return .finish
        case .answer(.success(var response)):
            response.elapsedMs = elapsedMs(since: start)
            if isVerifying { verifyTotalMs += response.elapsedMs }
            // Clear a stale network warning once a real provider turn succeeds cleanly
            status.update {
                $0.networkBadge = nil
                $0.networkPrompt = nil
            }
            return await decide(response, &turn)
        case .answer(.failure(let error)):
            let (net, diagnosis, message) = await diagnose(errorText(error))
            if [.quotaExceeded, .authRequired, .invalidModel].contains(diagnosis) {
                providers.invalidateReadiness(cfg.provider)
            }
            if await retryOffline(diagnosis, turn) { return .again }
            if isStopped { return finishCancelled(turn) }
            providerBlocked = diagnosis == .quotaExceeded
            status.update { $0.setNetwork(net) }
            log(turn.step, .error, "Provider Error", message, ms: elapsedMs(since: start))
            summary = message
            return .finish
        }
    }

    /// Races the model turn against Stop, live speech, and validated streamed actions.
    private func waitForReply(
        _ request: TurnRequest, _ turn: inout Turn, _ start: ContinuousClock.Instant
    ) async -> Reply {
        let runsStreamed = cfg.streamingExecution
            && ProviderEngine.capabilities(cfg.provider).supportsStreamingActions
        let stream = ReplyStream(parsingActions: runsStreamed, status, bell) { [traces, runId, started] milestone in
            let ms = elapsedMs(since: started)
            traces.updateMetrics(runId) { $0[keyPath: milestone] = $0[keyPath: milestone] ?? ms }
        }
        let job = bell.start { [providers, cfg] in
            try await providers.sendTurn(cfg.provider, byok: cfg.api(), req: request) { stream.receive($0) }
        }
        let slowAfter = Duration.seconds(6)
        let slowTimer = bell.ring(after: slowAfter)
        defer {
            slowTimer.cancel()
            stream.close()
        }
        func dropTurn(_ why: Reply) -> Reply {
            job.cancel()
            providers.cancelInflight(cfg.provider)
            return why
        }

        var shownSlow = false
        var lastStreamed: PlannedStep?
        var windowGuard = WindowPinnedStreamGuard(hwnd: lastSnap?.window.hwnd ?? 0)
        while true {
            if isStopped {
                acknowledgeStop()
                return dropTurn(.interrupted)
            }
            // New words come before the reply and before its first actions: both were made without them.
            let heard = listen(&turn)
            for ev in turn.screenChanges where ev.source == .domChange {
                turn.domChanged = true
                if let change = screenChange(ev) {
                    log(turn.step, .domChangeSteer, "DOM Changed (mid-turn)", change)
                }
            }
            turn.screenChanges = []
            if heard == .overturned { return dropTurn(transition == nil ? .outdated : .interrupted) }
            if isOutdated(turn) { return dropTurn(.outdated) }
            if let result = job.result { return .answer(result) }
            if runsStreamed && pinnedHwnd == nil, let action = stream.nextAction() {
                if !(await runStreamed(action, &turn, &windowGuard, &lastStreamed)) {
                    return dropTurn(transition == nil ? .outdated : .interrupted)
                }
                continue
            }
            if !shownSlow && ContinuousClock.now - start >= slowAfter {
                shownSlow = true
                await showSlowTurn(start)
                continue
            }
            await idle()
        }
    }

    private func showSlowTurn(_ start: ContinuousClock.Instant) async {
        let net = await untilStopped { [harness, providers, cfg] in
            await harness.networkHealth(providers, cfg, force: false)
        }
        guard let net else { return }
        let message = diagnoseSlowTurn(elapsedMs: elapsedMs(since: start), modelLabel: modelLabel, net: net)
        status.update {
            $0.setNetwork(net)
            $0.statusText = message
            $0.thinkingText = message
        }
    }

    /// Whether the running turn is no longer worth waiting for.
    private func isOutdated(_ turn: Turn) -> Bool {
        // A plan made from half a sentence is not carried out, so ask again at once with all of it.
        if turn.planRevised || turn.isFromElsewhere || (isPlanStale(turn) && input.isFinal) { return true }
        // If the updated utterance now matches an instant <20ms local fast-path
        // (e.g. "But can you open LinkedIn" / "Cool so can you go to chess.com")
        // before Turn 1 has executed anything, preempt the slow LLM call immediately!
        // Otherwise it is continuous speech or a follow-up in the same mic session:
        // let the current plan finish.
        return turn.steered != nil && lastReport.isEmpty && turn.streamedReports.isEmpty && pinnedHwnd == nil
            && intent.overturned == nil && earlyLaunch() != nil
    }

    /// Safe early streaming dispatch (EVA2.md §3): executes validated complete safe navigation/discovery actions
    /// as tokens stream in, deduplicated by (runId, planRevision, seq) so the final response NEVER replays them!
    /// False when the user wants something else now.
    private func runStreamed(
        _ action: StreamedAction, _ turn: inout Turn, _ windowGuard: inout WindowPinnedStreamGuard,
        _ last: inout PlannedStep?
    ) async -> Bool {
        let planned = action.step
        if action.isConsequential || target(of: planned.tool, planned.args).isConsequential || !["open_url", "open_app", "switch_tab", "list_apps"].contains(planned.tool)
            || !(isSettled || isHarmless(planned.tool, planned.args))
            || windowGuard.shouldHoldStreamStep(planned) || planned == last { return true }
        let key = ActionKey(runId: runId, planRevision: turn.planRevision, seq: action.seq)
        let verdict = gate.checkAndCommit(DispatchCheck(
            key: key,
            actionCancelGeneration: cancelEpoch, currentCancelGeneration: hub.cancelEpoch,
            actionDomGeneration: gate.domGeneration, providerReady: true, tool: planned.tool, args: planned.args,
            boundWindow: nil, currentWindow: nil, consequentialAuthorized: false))
        if verdict != .allow { return true }
        last = planned
        windowGuard.noteDispatched(planned)
        streamedActions += 1
        recordFirstDispatch()
        logTool(turn.step, .streamAction, "Streamed #\(action.seq) · \(planned.tool)", planned.tool, planned.args)

        let done: ExecutedAction
        switch await runTool(planned, observeAfter: true, &turn) {
        case .done(.success(let action)): done = action
        case .overturned: return false
        case .done(.failure), .stopped, .heard: return true
        }
        execTotalMs += done.durationMs
        if isMutatingDesktopTool(done.tool) { modelExecutedActions += 1 }
        if done.tool != "list_apps" { checkPassed = false }
        recordFirstEffect()
        turn.streamedReports.append("- \(done.tool): \(done.output)")
        taskRecord.recordEffect(step: turn.step, tool: done.tool, summary: done.summary, state: .executed)
        if let snap = done.newSnapshot {
            harness.recordSnapshotVisit(snap)
            gate.noteDomRefreshed()
            windowGuard.onFreshObservation(snap.window.hwnd)
            lastSnap = snap
        }
        return true
    }
}
