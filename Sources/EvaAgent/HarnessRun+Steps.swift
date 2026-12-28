// What happens with the model's reply: checking "done", and running the planned steps one by one.

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

/// Tools that leave the desktop as it is.
let passiveTools: Set<String> = [
    "screenshot", "snippet", "inspect", "wait", "watch_dom", "list_apps", "list_files", "list_windows", "read_file",
    "clipboard_read", "memory_save", "memory_read", "memory_search", "annotate_screen", "highlight",
    "clear_annotations", "show_numbers", "hide_numbers",
]

private let gameNotOver = "[GAME NOT OVER]: The Chess game is STILL ACTIVE (no Rematch / Checkmate / Game Over popup in DOM yet)! "

extension HarnessRun {
    // MARK: Reading the reply

    func decide(_ response: TurnResponse, _ turn: inout Turn) async -> Flow {
        let step = turn.step, ms = response.elapsedMs
        let thoughts = response.thoughts.trimmed()
        if !thoughts.isEmpty { log(step, .modelThought, "Model Reasoning (\(ms)ms)", thoughts, ms: ms) }

        let decision: AgentDecision
        do {
            decision = try extractDecision(response.rawText)
        } catch {
            return noteUnreadable(response, error, step)
        }
        modelReady = true
        providers.markReady(
            cfg.provider, byok: cfg.api(), model: cfg.model, effort: cfg.reasoningEffort, latencyMs: ms)
        parseFailures = 0

        switch decision {
        case .done(let thought, let claim):
            // A CLI may mistake the absence of an in-process canvas for a missing
            // renderer. Recover once, without repeating any already executed action.
            if turn.isPaintPlan && verifyPasses == 0 && !remindedRenderer && isMissingDrawTool(claim) {
                remindedRenderer = true
                recoveryNote = "Return JSON coordinates for the external renderer. The renderer accepts draw_strokes directly. No local tool invocation is needed."
                log(step, .statusUpdate, "Requesting drawing geometry", recoveryNote)
                return .again
            }
            if let thought { log(step, .modelThought, "Plan Thought", thought) }
            return await judgeDone(claim, response, &turn)
        case .steps(let thought, let steps) where steps.isEmpty:
            log(step, .statusUpdate, "No action yet", thought ?? "", ms: ms)
            if await settle(&turn) == .overturned { return .again }
            if input.isFinal {
                recoveryNote = "Your last plan had no steps and the user has finished speaking. Act on the full goal now, or ask what they mean with {\"done\":\"...\"}."
            }
            return .again
        case .steps(let thought, let steps):
            if turn.isPaintReview && !isAllowedPaintFix(steps) {
                summary = "Drawing made. Verification requested another redraw, so I stopped to preserve the canvas."
                log(step, .error, "Prevented repeated drawing", summary)
                return .finish
            }
            if let thought {
                status.update { $0.thinkingText = thought }
                log(step, .modelThought, "Plan Thought", thought, ms: ms)
            }
            return await runSteps(steps, &turn)
        }
    }

    private func noteUnreadable(_ response: TurnResponse, _ error: Error, _ step: Int) -> Flow {
        let ms = response.elapsedMs, provider = cfg.provider.displayName
        // ACP can return a quota warning as a successful text completion.
        if let message = providerLimit(response.rawText, provider) {
            providerBlocked = true
            providers.invalidateReadiness(cfg.provider)
            log(step, .error, "Provider limit", message, ms: ms)
            summary = message
            return .finish
        }
        parseFailures += 1
        escalation.recordStuck(cfg.stuckEscalationModel)
        if parseFailures >= 2 {
            summary = "\(provider) returned two unreadable plans. Try again or switch models."
            log(step, .error, "Invalid model response", summary, ms: ms)
            return .finish
        }
        log(step, .error, "Parse Recovery", "\(errorText(error))\nRaw output:\n\(response.rawText)", ms: ms)
        recoveryNote = "Your last response was not valid JSON. Reply ONLY with {\"tool\":\"...\",\"args\":{...}} or {\"done\":\"...\"}."
        return .again
    }

    // MARK: Done

    private var canStillVerify: Bool { verifyPasses < maxVisualVerifyPasses && !isStopped }

    private func isUnexecuted(_ claim: String) -> Bool {
        modelExecutedActions == 0 && unexecutedDoneRejects == 0 && !isStopped
            && shouldRejectUnexecutedDone(input.text, claim)
    }

    private func judgeDone(_ claim: String, _ response: TurnResponse, _ turn: inout Turn) async -> Flow {
        let step = turn.step
        // Reject empty/ellipsis placeholder done responses (e.g. model echoing "...")
        // so they NEVER pollute session history or skip requested actions!
        if isPlaceholderDone(claim) {
            log(step, .statusUpdate, "Rejected placeholder done", "Raw: \(response.rawText.scalarPrefix(240))")
            recoveryNote = "Invalid placeholder summary '\(claim.trimmed())'. You MUST execute the remaining tool actions for goal \"\(input.text)\" (e.g. snippet, switch_tab, click, type_text) and only return a real verified summary once ALL parts of the goal are finished."
            return .again
        }
        let isOpenQuestion = isClarificationOrIncomplete(claim)
        // Reject premature "checkmate/won" claims on Chess.com/Lichess when the live
        // DOM still shows an active game (no Rematch / Checkmate / Game Over popup)!
        if !isOpenQuestion, let snap = lastSnap, shouldRejectPrematureChessDone(snap, input.text) {
            log(step, .statusUpdate, "Rejected premature chess done", claim)
            recoveryNote = gameNotOver + "Do NOT claim checkmate early — inspect the live board image & move list and play your next move IMMEDIATELY!"
            return .again
        }
        // If the user is STILL mid-sentence (!isFinal), wait for the rest of
        // their sentence before concluding so mid-sentence execution never cuts off!
        if await settle(&turn) == .overturned { return .again }
        // If a new user voice/text steer arrived during this turn, don't finish early!
        if let goal = turn.steered {
            recoveryNote = "User just added more instruction mid-flight: \"\(goal.text)\". Continue fulfilling the updated goal."
            return .again
        }
        if turn.isContinuous && !isStopped && !isOpenQuestion { return await keepWatching(claim, &turn) }
        if needsVisualVerify && canStillVerify && !isOpenQuestion, let note = await attachVerificationFrame(step) {
            recoveryNote = note
            return .again
        }
        if isUnexecuted(claim) {
            unexecutedDoneRejects += 1
            recoveryNote = "You have NOT executed any UI actions yet (0 clicks/scrolls/pastes/edits ran). NEVER claim actions were completed without calling the tools first — emit the actual tool calls for the user's goal now!"
            log(step, .localDecision, "Rejected 0-action hallucinated done", recoveryNote)
            return .again
        }
        if missingVisualChecks == 0 && !sawVisualOnLastTurn && pinnedHwnd == nil && !isStopped
            && shouldVisuallyVerifyMissingClaim(claim), await attachMissingClaimCheck(step) { return .again }

        success = !isOpenQuestion
        summary = claim
        if success && !pending.isEmpty {
            transition = .finished
            return .again
        }
        log(step, success ? .runCompleted : .statusUpdate, success ? "Done" : "Needs Input", summary, ms: runMs)
        return .finish
    }

    /// In continuous "until I say stop" mode, keeps monitoring passively instead of ending early.
    private func keepWatching(_ claim: String, _ turn: inout Turn) async -> Flow {
        log(turn.step, .statusUpdate, "Continuous mode active · watching for next reply", claim)
        status.update {
            $0.publishReply(claim)
            $0.beginTool("watch_dom", .null)
        }
        let wait = PlannedStep(tool: "wait", args: ["ms": 15000, "until_change": true])
        switch await runTool(wait, observeAfter: true, &turn, endsOnSpeech: true) {
        case .stopped, .overturned, .heard: return .again
        case .done(.failure): break
        case .done(.success(let action)):
            lastReport = action.output
            if let snap = action.newSnapshot { lastSnap = snap }
            if action.abortedByUser || isStopped {
                summary = "Stopped by user."
                return .finish
            }
        }
        recoveryNote = "Continuous mode is still active until the user says stop. Check the latest messages/screen and continue replying or call wait({\"ms\":15000,\"until_change\":true}) if still waiting."
        return .again
    }

    // MARK: Planning the batch

    /// While reviewing a drawing, only a small fix or an export may follow, never another redraw.
    private func isAllowedPaintFix(_ steps: [PlannedStep]) -> Bool {
        func only(_ tools: String...) -> Bool { steps.allSatisfy { tools.contains($0.tool) } }
        if steps.count <= 6 && only("snippet", "hotkey", "switch_tab", "window_control", "done") { return true }
        if verifyPasses >= maxVisualVerifyPasses { return false }
        if steps.count <= 24 && only("click", "snippet", "done") { return true }
        guard steps.count == 1, steps[0].tool == "draw_strokes", let lines = try? parseDrawStrokesArgs(steps[0].args)
        else { return false }
        return lines.count <= 5 && lines.reduce(0) { $0 + $1.count } <= 48
    }

    /// Whether to look at the screen after step `i`.
    private func needsLook(after i: Int, _ steps: [PlannedStep], _ snap: UiSnapshot?, inCanvas: Bool) -> Bool {
        if i + 1 == steps.count { return true }
        let current = steps[i], next = steps[i + 1]
        // The batch terminates immediately on the next step, so never waste
        // 450–1950ms on a snapshot that gets discarded!
        if next.tool == "done" && input.isFinal { return false }
        let isPlainSleep = current.tool == "wait" && !hasSemanticDomWatch(current.args)
            && current.args["until_change"]?.boolValue != true
        let navigates = !isPlainSleep && [
            "open_url", "switch_tab", "open_app", "open_path", "window_control", "focus_window", "wait", "watch_dom",
            "inspect",
        ].contains(current.tool)
        let nextCaptures = ["screenshot", "snippet"].contains(next.tool)
        // Inside Paint/Excalidraw/Figma/Blender, toolbar buttons stay fixed
        // across clicks/draws: execute the entire drawing + fill batch in
        // ONE fluid sweep and observe/verify ONCE at the end!
        if inCanvas && !navigates && !nextCaptures { return false }
        if !StepExpectation.fromStep(current).isEmpty { return true }
        // Never skip post-action observation on download icons, dropdowns,
        // or raw browser (x,y) clicks: a Downloads flyout or layout shift
        // can cover or move the next click immediately!
        if isDownloadOrPopupTrigger(current, snap) { return true }
        if canQuickClickNext(current, next, activeWindow: snap) { return false }
        return ["id", "one_of", "name"].contains { next.args[$0] != nil } || nextCaptures || navigates
    }

    // MARK: Running the batch

    /// Facts about the whole batch.
    private struct Batch {
        /// What the model saw when it planned.
        var plannedOn: UiSnapshot?
        var count: Int
        var draws: Bool
        var needsVerify: Bool
    }

    /// What to do after a step.
    private enum Next {
        case step
        /// Skip the rest and plan again.
        case plan
        /// Like `plan`, but at once, without noting the results of the batch.
        case leave
        /// End the run.
        case end
    }

    /// Executes the ENTIRE planned step sequence without any arbitrary step cap
    /// (like a coding agent completing the full edit, then verifying once).
    private func runSteps(_ planned: [PlannedStep], _ turn: inout Turn) async -> Flow {
        let snap = lastSnap
        var steps = planned
        if snap.flatMap(excalidrawCanvasHint) != nil,
           !steps.contains(where: { ["switch_tab", "open_url", "focus_window", "open_app"].contains($0.tool) }) {
            steps = Shapes.native(steps, input.text)
        }
        // Don't transform outlines independently of subsequent bucket fills.
        if steps.drop(while: { $0.tool != "draw_strokes" }).dropFirst()
            .contains(where: { ["click", "drag", "draw_strokes"].contains($0.tool) }) { turn.paper = nil }
        let inCanvas = snap.map(isCanvasAppSnap) ?? false
        let batch = Batch(
            plannedOn: snap, count: steps.count, draws: steps.contains { $0.tool == "draw_strokes" },
            needsVerify: snap.map(isChessSnap) != true && isVisualCreationBatch(steps, inCanvas, input.text)
                && verifyPasses < maxVisualVerifyPasses)
        let looks = steps.indices.map { needsLook(after: $0, steps, snap, inCanvas: inCanvas) }

        // Pause background DOM event snapshots while tools execute, so they NEVER queue ahead of them.
        // Each click, scroll and hotkey gives the pointer back by itself, so the user keeps control of it.
        watchDom(false)
        var reports = turn.streamedReports
        var next = Next.step
        for (i, step) in steps.enumerated() {
            next = await runStep(step, i, batch, observeAfter: looks[i], &turn, &reports)
            if next != .step { break }
        }
        if next == .leave { return .again }
        watchDom(cfg.domEventSteering)
        if !reports.isEmpty { lastReport = reports.joined(separator: "\n") }
        return next == .end ? .finish : .again
    }

    private func runStep(
        _ original: PlannedStep, _ index: Int, _ batch: Batch, observeAfter: Bool, _ turn: inout Turn,
        _ reports: inout [String]
    ) async -> Next {
        var planned = original
        // Never replay an action that already executed incrementally during streaming!
        let key = ActionKey(runId: runId, planRevision: turn.planRevision, seq: UInt64(index + 1))
        if gate.alreadyExecuted(key) { return .step }
        let stepsLeft = batch.count - index
        if let next = await hearUser(planned, stepsLeft, &turn) { return next }
        // If the DOM already changed mid-turn, convert ONLY a standalone first non-semantic `wait` into an
        // instant `inspect`. NEVER convert a chained post-action `wait` or any semantic trigger!
        if shouldConvertMidTurnWait(turn.domChanged, index, planned) {
            planned = PlannedStep(tool: "inspect", args: [:])
            turn.domChanged = false
        }
        if isStopped { return .end }
        if planned.tool == "done" { return await finishBatch(planned, turn) }
        // The rest of the plan was made for a screen the user has since had their hands on.
        if await yieldToUser(turn.step) { return isStopped ? .end : .plan }

        guard let bound = bind(planned, index, batch) else {
            reports.append("No unique enabled button for \(planned.args["one_of"]?.stringValue ?? ""). Inspect the current UI.")
            return .plan
        }
        planned = bound
        if let refusal = destination(of: planned)?.refusal(live: nil) {
            escalation.recordStuck(cfg.stuckEscalationModel)
            log(turn.step, .localDecision, "Held back \(planned.tool)", refusal)
            reports.append("- \(planned.tool) ERROR: \(refusal)")
            return .plan
        }
        if let next = await authorize(original, planned, key, isFirst: index == 0, turn) { return next }
        // The confirmation popup and the checks above took time.
        if let next = await hearUser(planned, stepsLeft, &turn) {
            gate.withdraw(key)
            return next
        }
        if planned.tool == "draw_strokes", let paper = turn.paper { fitPaper(&planned.args, paper) }
        noteRepeats(planned, turn)

        harness.setStatusText("Step \(turn.step) · \(planned.tool)")
        status.update { $0.beginTool(planned.tool, planned.args) }
        logTool(turn.step, .toolCall, "Tool: \(planned.tool)", planned.tool, planned.args)
        // Pinned test actions must not follow a foreground switch, including
        // one that happened while the provider was still planning.
        if let hwnd = pinnedHwnd, await !holdsFocus(hwnd) {
            summary = "Sandbox lost focus. Stopped before sending input."
            return .end
        }

        let result: Result<ExecutedAction, Error>
        switch await execute(planned, key, stepsLeft, observeAfter: observeAfter, &turn) {
        case .done(let r): result = r
        case .interrupted(let next): return next
        }
        switch result {
        case .success(let action):
            return await noteResult(
                action, planned, isLast: index + 1 == batch.count, batch, observeAfter: observeAfter, turn, &reports)
        case .failure(let error):
            let message = errorText(error)
            if message.containsText(userTookControlMessage) {
                // Not a mistake of the model's: wait for the user, then plan again from a fresh look.
                status.update { $0.actionFlash = nil }
                log(turn.step, .statusUpdate, "Paused \(planned.tool)", message)
                reports.append("- \(planned.tool) was interrupted: \(message)")
                if await !yieldToUser(turn.step) {
                    // The pointer has already come to rest.
                    isScreenStale = true
                    recoveryNote = "The user moved the pointer while '\(planned.tool)' ran, so it may not have finished. "
                        + "Inspect the current UI before acting."
                }
                return isStopped ? .end : .plan
            }
            // "stale_target" says that the controls are not what the model saw, and other failures often mean it.
            isScreenStale = true
            escalation.recordStuck(cfg.stuckEscalationModel)
            status.update { $0.actionFlash = nil }
            log(turn.step, .error, "Tool Error", "Error in \(planned.tool): \(message)")
            reports.append("- \(planned.tool) ERROR: \(message)")
            if verifyPasses > 0 && lastSnap.map(isCanvasAppSnap) == true {
                // Don't burn a visual verification pass on a coordinate/tool error:
                // retry the polish fix cleanly!
                needsVisualVerify = true
                verifyPasses -= 1
            }
            return .plan
        }
    }

    /// Ties the step to a control on the current screen. `nil` when `one_of` does not match exactly one button.
    private func bind(_ planned: PlannedStep, _ index: Int, _ batch: Batch) -> PlannedStep? {
        var planned = planned
        // Step 2+ may name an ID from the planned snapshot. Use the element's name instead, so mid-batch
        // DOM insertions (like Calculator's Expression label) never make it hit something else.
        if index > 0, case .object(var fields) = planned.args, fields["name"] == nil,
           let id = fields["id"]?.stringValue, let node = batch.plannedOn?.findNode(id: id, name: nil),
           !node.name.isEmpty {
            fields["name"] = .string(node.name)
            fields["id"] = nil
            planned.args = .object(fields)
        }
        // A watch may resolve to different buttons on the final round.
        // Bind only after the watch, never to an ID from before submission.
        if planned.tool == "click", let names = planned.args["one_of"]?.stringValue {
            guard let snap = lastSnap, snap.window.hwnd == batch.plannedOn?.window.hwnd,
                  let node = enabledButton(snap, names)
            else { return nil }
            planned.args = ["id": .string(node.id), "name": .string(node.name)]
        }
        return planned
    }

    func target(of tool: String, _ args: JSONValue) -> StepTarget {
        stepTarget(tool, args, on: lastSnap, numbers: executor.numbers, typedInto: typedInto)
    }

    /// Passes the step through the execution gate and, if it is consequential, asks the user. `bound` is the step as
    /// it will run. `nil` allows it, `.step` skips it.
    private func authorize(
        _ planned: PlannedStep, _ bound: PlannedStep, _ key: ActionKey, isFirst: Bool, _ turn: Turn
    ) async -> Next? {
        let window = lastSnap?.window
        let touched = self.target(of: bound.tool, bound.args)
        let target = taskRecord.boundTarget.flatMap { $0.valid ? $0.toWindowBinding() : nil }
        var check = DispatchCheck(
            key: key, actionCancelGeneration: cancelEpoch, currentCancelGeneration: hub.cancelEpoch,
            actionDomGeneration: gate.domGeneration, providerReady: modelReady, tool: planned.tool, args: planned.args,
            boundWindow: target,
            currentWindow: window.map { WindowBinding(hwnd: $0.hwnd, processName: $0.processName, title: $0.title) },
            consequentialAuthorized: taskRecord.draft.map { !$0.heldByUser } ?? true)
        check.targetIsConsequential = touched.isConsequential
        switch gate.checkAndCommit(check) {
        case .allow: break
        case .rejectStaleGeneration, .holdReadinessUnknown: return .end
        case .rejectDuplicate: return .step
        case .holdNavigationBarrier(let reason), .holdAuthorizationRequired(let reason),
             .holdUncertainDelivery(let reason):
            recoveryNote = reason
            return .plan
        case .rejectWindowChanged(let expected, let actual):
            recoveryNote = "Active window changed from '\(expected)' to '\(actual)'; inspect current screen before acting."
            return .plan
        }

        if isFirst && planned.tool == "click", let guess = turn.firstPress, !guess.isConsequential, !guess.isProtected,
           planned.args["id"]?.stringValue == guess.elementId
            || planned.args["name"]?.stringValue?.equalsIgnoringASCIICase(guess.name) == true {
            log(turn.step, .localDecision, "Speculative first_press hit (0ms gate)",
                "Matched prefetched safe target \(guess.elementId) \"\(guess.name)\"")
        }
        return await confirm(bound, touched, step: turn.step) ? nil : .end
    }

    /// Asks the user about a consequential step. False ends the run.
    func confirm(_ planned: PlannedStep, _ target: StepTarget, step: Int) async -> Bool {
        guard cfg.confirmDialogEnabled, pinnedHwnd == nil, let confirm = harness.confirmHandler, target.isConsequential
        else { return true }
        let action = confirmationCaption(planned.tool, planned.args, target), title = lastSnap?.window.title ?? ""
        var detail = planned.args
        if let node = target.node, case .object(var fields) = detail {
            fields["on_screen"] = .string("\(node.role) \"\(node.name)\"")
            detail = .object(fields)
        }
        let question = bell.start { [detail] in
            try await offload { confirm(action, title, detail.jsonString) }
        }
        while question.result == nil && !isStopped { await bell.wait() }
        // An answer that comes together with Stop does not count.
        if isStopped {
            question.cancel()
            acknowledgeStop()
            return false
        }
        if case .success(true)? = question.result { return true }
        verificationState = .blocked
        success = false
        summary = "Blocked consequential action '\(planned.tool)' — denied in Confirm dialog."
        log(step, .localDecision, "Confirm dialog denied", summary)
        return false
    }

    /// Looks for speech before a step, and waits for the end of the sentence if the step needs it. `nil` lets the
    /// step run.
    private func hearUser(_ planned: PlannedStep, _ stepsLeft: Int, _ turn: inout Turn) async -> Next? {
        // Opening, focusing and reading go on while the user speaks. Everything else needs the whole sentence.
        let needsEnd = planned.tool == "done" || !isHarmless(planned.tool, planned.args)
        let heard = needsEnd ? await settle(&turn) : listen(&turn)
        if heard == .overturned { return dropPlan(stepsLeft) }
        if turn.planRevised || (needsEnd && isPlanStale(turn)) { return planAgain(stepsLeft, turn) }
        if planned.tool == "done" && turn.steered != nil {
            recoveryNote = "The user added to the request. Cumulative goal so far: \"\(input.text)\". Do NOT call done yet; act on the latest chunk or continue."
            return .plan
        }
        if planned.tool == "wait" && (turn.steered != nil || !input.isFinal) {
            if await waitForWords(140, &turn) == .overturned { return dropPlan(stepsLeft) }
            recoveryNote = "Do NOT use wait while the user is speaking! Act immediately on what they've said so far (open or focus the app or page, inspect, screenshot 144p): \"\(input.text)\""
            return .plan
        }
        return nil
    }

    /// The user wants something else, so none of the steps left may run.
    private func dropPlan(_ stepsLeft: Int) -> Next {
        intent.overturned?.dropped = stepsLeft
        return transition == nil && !intent.isDismissed ? .plan : .leave
    }

    private func planAgain(_ stepsLeft: Int, _ turn: Turn) -> Next {
        let why = turn.planRevised ? "The user changed the request" : "The plan was made before the user finished the sentence"
        recoveryNote = "\(why), so the last \(stepsLeft) planned steps were not run. Updated goal: \"\(input.text)\". Plan again from the current screen, without repeating finished steps."
        // Queued steps may have skipped observation, so look again before planning.
        if pinnedHwnd == nil { lastSnap = nil }
        return .plan
    }

    /// Judges a `done` at the end of a batch.
    private func finishBatch(_ planned: PlannedStep, _ turn: Turn) async -> Next {
        if turn.isContinuous && !isStopped {
            recoveryNote = "Continuous mode is active until the user says stop — do NOT call done; call wait({\"ms\":15000,\"until_change\":true}) to watch for the next reply!"
            return .plan
        }
        if let snap = lastSnap, shouldRejectPrematureChessDone(snap, input.text) {
            recoveryNote = gameNotOver + "Inspect the live board and play your next move IMMEDIATELY!"
            return .plan
        }
        if needsVisualVerify && canStillVerify, let note = await attachVerificationFrame(turn.step) {
            recoveryNote = note
            return .plan
        }
        summary = planned.args["summary"]?.stringValue ?? "Completed."
        // Reject hallucinated 0-action `done` on cheap low-reasoning models when
        // the user explicitly asked for interactive UI actions (click/scroll/type/
        // draw/paste/copy) and the model has executed ZERO desktop actions yet.
        if isUnexecuted(summary) {
            unexecutedDoneRejects += 1
            recoveryNote = "You have NOT executed any UI actions yet (0 clicks/scrolls/edits ran). NEVER claim actions were completed without calling the tools first — emit the actual tool calls for the user's goal now!"
            return .plan
        }
        // If a canvas visual review admits an uncolored/unfinished part while we still
        // have polish budget left, reject premature `done` and finish it cleanly!
        let low = summary.asciiLowercased()
        let admitsUnfinished = [
            "remains uncolored", "still uncolored", "uncolored", "not yet colored", "still unfilled", "half finished",
            "still missing",
        ].contains { low.containsText($0) }
        if admitsUnfinished && canStillVerify && lastSnap.map(isCanvasAppSnap) == true {
            recoveryNote = "You reported an unfinished part ('\(summary)'). Finish coloring/fixing that remaining part in ONE clean batch now before calling done!"
            return .plan
        }
        success = !isClarificationOrIncomplete(summary)
        if success && !pending.isEmpty && !isPlaceholderDone(summary) {
            transition = .finished
            return .leave
        }
        log(turn.step, .runCompleted, success ? "Done" : "Needs Input", summary)
        return .end
    }

    /// Loop guard (allows repeated passive `wait`/`watch_dom` monitors in continuous mode).
    private func noteRepeats(_ planned: PlannedStep, _ turn: Turn) {
        let args = planned.args
        let isPassiveWatch = turn.isContinuous && ["wait", "watch_dom"].contains(planned.tool)
            && (args["until_change"]?.boolValue == true
                || ["watch_text", "wait_for", "wait_gone", "watch_id", "watch_name"].contains { args[$0] != nil })
        if isPassiveWatch { return }
        let signature = "\(planned.tool):\(args.jsonString)"
        guard signature == lastToolSignature else {
            lastToolSignature = signature
            repeatCount = 0
            return
        }
        repeatCount += 1
        if repeatCount >= 2 {
            escalation.recordStuck(cfg.stuckEscalationModel)
            recoveryNote = "Repeated '\(planned.tool)' with no progress. Try a different element, hotkey, coordinate click, or screenshot(resolution=\"480p\")."
        }
    }

    private func holdsFocus(_ hwnd: Int) async -> Bool {
        let inFront = try? await offload { [desktop, executor] in
            if desktop.foreground() == hwnd { return true }
            try? executor.focusHwnd(hwnd)
            return desktop.foreground() == hwnd
        }
        return inFront ?? false
    }

    private enum Execution {
        case done(Result<ExecutedAction, Error>)
        case interrupted(Next)
    }

    /// Runs one tool while listening for Stop and speech.
    private func execute(
        _ planned: PlannedStep, _ key: ActionKey, _ stepsLeft: Int, observeAfter: Bool, _ turn: inout Turn
    ) async -> Execution {
        let isWatch = ["wait", "watch_dom"].contains(planned.tool), before = intent.effectCount
        switch await runTool(planned, observeAfter: observeAfter, &turn, endsOnSpeech: isWatch) {
        case .done(let result): return .done(result)
        case .stopped:
            summary = "Cancelled by user."
            return .interrupted(.end)
        case .overturned:
            // The step that was stopped counts as done as far as it got, which the note tells.
            let hasStarted = intent.effectCount > before
            if !hasStarted { gate.withdraw(key) }
            return .interrupted(dropPlan(stepsLeft - (hasStarted ? 1 : 0)))
        case .heard:
            if isWatch {
                watchDom(cfg.domEventSteering)
                return .interrupted(.leave)
            }
            if intent.effectCount == before { gate.withdraw(key) }
            return .interrupted(planAgain(stepsLeft, turn))
        }
    }

    // MARK: After a step

    private func noteResult(
        _ action: ExecutedAction, _ planned: PlannedStep, isLast: Bool, _ batch: Batch, observeAfter: Bool,
        _ turn: Turn, _ reports: inout [String]
    ) async -> Next {
        let step = turn.step
        execTotalMs += action.durationMs
        if isMutatingDesktopTool(action.tool) { modelExecutedActions += 1 }
        // Whatever was checked before no longer describes the result.
        if !passiveTools.contains(action.tool) { checkPassed = false }
        if ["click", "type_text"].contains(action.tool) { typedInto = target(of: action.tool, planned.args).node }
        recordFirstDispatch()
        recordFirstEffect()
        taskRecord.recordEffect(step: step, tool: action.tool, summary: action.summary, state: .executed)
        if lastSnap.map(isCanvasAppSnap) == true { trackCanvas(action.tool, planned.args) }
        if let image = action.attachedImage { screenshotBytes += UInt64(image.base64Data.utf8.count) }
        if action.newSnapshot == nil && !passiveTools.contains(action.tool) { isScreenStale = true }
        if let snap = action.newSnapshot {
            isScreenStale = false
            gate.noteDomRefreshed()
            harness.verifier.noteSceneMutated(targetHwnd: snap.window.hwnd, execMs: action.durationMs)
        }
        // Brief 30ms inter-step settle so Chromium/Docs processes focus or hotkeys
        // without paying 300-450ms for an unused intermediate DOM scan.
        if !observeAfter { await pause(30) }
        let entry = "\(action.summary) (\(action.durationMs)ms)"
        status.update {
            $0.statusText = action.summary
            $0.toolText = entry
            $0.logTool(entry)
        }
        log(step, .toolResult, entry, action.output, ms: action.durationMs)

        let changed = lastSnap.map { action.newSnapshot?.diff(from: $0) != nil } ?? false
        progress.observe(planned, changed: changed)
        if changed {
            escalation.recordProgress()
            if isFilterOrDropdown(planned) {
                reports.append("- [LAYOUT CHANGED]: Dropdown/filter changed — do NOT reuse old (x,y) click coordinates from earlier turns; re-read fresh UIA IDs/positions (or take a 360p screenshot) for shifted icons!")
            }
        }
        reports.append("- \(action.tool): \(action.output)")
        memory.noteAction("\(action.summary): \(action.output.scalarPrefix(120))")
        noteImage(action.attachedImage, planned, batch)

        var observed = action.newSnapshot
        if let hwnd = pinnedHwnd, let snap = observed, snap.window.hwnd != hwnd {
            observed = await untilStopped { [desktop] in try await desktop.snapshotWindow(hwnd, 90) }
            if observed == nil {
                summary = isStopped ? "Cancelled by user." : "Sandbox window no longer available."
                return .end
            }
        }
        if let snap = observed {
            harness.recordSnapshotVisit(snap)
            let verdict = verifyStepPostcondition(planned, before: lastSnap, after: snap, isFinalStep: isLast)
            if isLast, let old = lastSnap, let diff = snap.diff(from: old) {
                log(step, .domSnapshot, "Post-action DOM Diff (\(snap.nodes.count) nodes)", diff, ms: snap.capturedMs)
            }
            lastSnap = snap
            if case .halt(let reason) = verdict {
                log(step, .statusUpdate, "Step Postcondition Halt", reason)
                recoveryNote = "Halted remaining batch steps after '\(planned.tool)': \(reason). Inspect the current UI and continue cleanly."
                return .plan
            }
            if !StepExpectation.fromStep(planned).isEmpty && !snap.isExcludedWindow { checkPassed = true }
        }
        if action.abortedByUser {
            summary = "Paused/cancelled by user override."
            return .end
        }
        return .step
    }

    private func isFilterOrDropdown(_ planned: PlannedStep) -> Bool {
        if ["select", "expand"].contains(planned.tool) { return true }
        let node = lastSnap?.findNode(id: planned.args["id"]?.stringValue, name: planned.args["name"]?.stringValue)
        return planned.tool == "click" && node.map { ["combo", "menu", "item", "tab"].contains($0.role) } == true
    }

    /// Hands a picture the model asked for to the next turn, or remembers that a drawing still has to be checked.
    private func noteImage(_ image: ChatImage?, _ planned: PlannedStep, _ batch: Batch) {
        if let image {
            pendingImages.append(image)
            guard needsVisualVerify, ["screenshot", "snippet"].contains(planned.tool) else { return }
            needsVisualVerify = false
            hasVerificationFrame = true
            status.update { $0.activity = .verifying }
            verifyPasses += 1
            if recoveryNote.isEmpty {
                recoveryNote = "[VISUAL VERIFY CHECKPOINT (PASS \(verifyPasses)/\(maxVisualVerifyPasses))]: Closely inspect the screenshot you just captured for unfilled gaps, seams, asymmetry, or missing details. Fix ALL visible defects in ONE polish batch now, or reply with {\"done\":\"<verified summary>\"} only if it visually looks clean and complete!"
            }
        } else if batch.needsVerify && (!batch.draws || ["draw_strokes", "drag"].contains(planned.tool))
            && !["screenshot", "snippet", "inspect", "wait", "memory_save", "memory_read", "memory_search"]
                .contains(planned.tool) {
            needsVisualVerify = true
        }
    }

    /// Tracks exact canvas shape geometry & labels across turns (100% general
    /// across Excalidraw, Figma, Paint, Slides, Miro, etc.)!
    private func trackCanvas(_ tool: String, _ args: JSONValue) {
        func int(_ key: String) -> Int? { args[key]?.intValue }
        switch tool {
        case "click":
            if let name = args["name"]?.stringValue, [
                "rectangle", "diamond", "ellipse", "oval", "circle", "arrow", "line", "draw", "text", "sticky note",
            ].contains(name.asciiLowercased()) { activeCanvasTool = name }
            if let x = int("x"), let y = int("y") { lastCanvasClick = (x, y) }
        case "drag":
            if let x0 = int("from_x"), let y0 = int("from_y"), let x1 = int("to_x"), let y1 = int("to_y") {
                taskRecord.recordCanvasDrag(activeCanvasTool, x0: x0, y0: y0, x1: x1, y1: y1)
            }
        case "type_text":
            if let text = args["text"]?.stringValue { taskRecord.attachCanvasLabel(clickXY: lastCanvasClick, text: text) }
        case "hotkey":
            let keys = (args["keys"]?.stringValue ?? "").asciiLowercased()
            if ["ctrl+a", "cmd+a"].contains(keys) {
                lastHotkeyWasSelectAll = true
            } else {
                if ["delete", "backspace"].contains(keys) && lastHotkeyWasSelectAll { taskRecord.clearCanvasShapes() }
                lastHotkeyWasSelectAll = false
            }
        default: break
        }
    }
}
