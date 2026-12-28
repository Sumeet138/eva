// What the user wants, in the order they said it, and the one way to run an action against it.
//
// `listen` is the only place that takes events out of the receiver and judges them. `follow` is the only place that
// waits for a tool, and it listens all the time while it does.

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

/// A sentence whose end never arrives counts as finished this long after its last word.
private let sentenceLimit = Duration.seconds(4)
/// The same while the microphone still hears a voice.
private let spokenSentenceLimit = Duration.seconds(8)

/// Everything about the user's words that the run keeps between turns.
struct IntentState {
    /// The goal before the first partial of an utterance, in case that utterance turns out to be nothing.
    struct Before {
        enum How { case merged, corrected, interrupted, replaced }
        var utterance: UInt64
        var input: SteerEvent
        var prefix: String
        var correctedGoal: String?
        var how = How.merged
    }

    /// Everything the user said up to this revision of the hub was judged.
    var revision: UInt64 = 0
    /// "Wait…" or "actually…" whose rest is still to come. It changes nothing by itself.
    var held: SteerEvent?
    var lastWords = ContinuousClock.now
    /// `input` counts as finished only because nothing more came.
    var isEndAssumed = false
    var before: Before?
    /// One utterance corrects once. Its later words belong to the correction.
    var correctedUtterance: UInt64?
    /// A correction that was heard, until the action it stopped is over.
    var correction: (goal: String, by: SteerEvent)?
    /// The change of task takes the running request back, unlike "okay, now open LinkedIn".
    var takesBack = false
    /// The previous goal comes back because the words that replaced it did not count.
    var isRestoring = false
    /// The run began with words that turned out not to be meant for Eva.
    var isDismissed = false
    /// The permit of the action that is running.
    var running: ActionPermit?
    /// What was done for the current goal, oldest first.
    var effects: [Effect] = []
    /// How many effects there were in the whole run.
    var effectCount = 0
    /// Told to the model until it has done something about it.
    var overturned: Overturned?
    /// The request that the current goal corrects.
    var correctedGoal: String?
    var aim: Aim?
    /// Text fields that the user selected with Eva Lens.
    var pinned: [UiNode] = []
    var lensId: UInt64?
}

extension HarnessRun {
    enum Heard { case same, added, overturned }

    /// The user finished the sentence that the goal comes from.
    var isSettled: Bool { input.isFinal && intent.held == nil }

    /// Nothing the user is saying could still change what a step should do.
    private var isQuiet: Bool { isSettled && !hub.speech.holdsActions(limit: speechHoldLimit) }

    // MARK: Listening

    /// Judges everything the user said so far, in order, and moves the run to that revision.
    /// After `.overturned` the plan is dead: go back to the start of the turn.
    func listen(_ turn: inout Turn) -> Heard {
        var heard = Heard.same
        while true {
            // Read first: whatever arrives after this makes the hub newer than what is judged below.
            let (latest, speech) = hub.intentAndSpeech
            while let ev = nextEvent() {
                guard ev.isUserIntent else {
                    turn.screenChanges.append(ev)
                    continue
                }
                switch judge(ev, &turn) {
                case .same: break
                case .added: heard = .added
                case .overturned: return overturn()
                }
            }
            switch noteEnding(speech, &turn) {
            case .same: break
            case .added: heard = .added
            case .overturned: return overturn()
            }
            intent.revision = latest
            if hub.intentRevision == latest {
                intent.running?.renew(latest, isSettled: isSettled)
                return heard
            }
        }
    }

    private func overturn() -> Heard {
        // A running action first has to end, so that what it did is known.
        if intent.running == nil { closeCorrection() }
        return .overturned
    }

    private func judge(_ ev: SteerEvent, _ turn: inout Turn) -> Heard {
        let isSame = ev.utterance != nil && ev.utterance == input.utterance && ev.session == input.session
        intent.lastWords = .now
        if isSame && intent.isEndAssumed { input.isFinal = false }
        intent.isEndAssumed = false
        if ev.signal == .hold && !ev.isFinal {
            intent.held = ev
            return .same
        }
        intent.held = nil
        if ev.isFinal {
            intent.before = nil
        } else if let id = ev.utterance, !isSame, intent.before?.utterance != id {
            intent.before = .init(
                utterance: id, input: input, prefix: committedPrefix, correctedGoal: intent.correctedGoal)
        }

        if let change = Agenda.route(input, ev) {
            transition = change
            let low = ev.text.lowercased().replacingText("’", with: "'")
            intent.takesBack = isExplicitCorrection(ev.text) || [
                "scratch", "instead", "didn't say", "didnt say", "why did you", "forget", "never mind", "nevermind",
                "cancel", "don't do",
            ].contains { low.containsText($0) }
            if case .interrupt = change { intent.before?.how = .interrupted }
            if case .replace = change { intent.before?.how = .replaced }
            return .overturned
        }
        let corrects = isExplicitCorrection(ev.text) || repeatsWithPlace(input.text, ev.text)
        if corrects && !isSame && (ev.utterance == nil || intent.correctedUtterance != ev.utterance) {
            intent.correctedUtterance = ev.utterance
            intent.correction = (input.text, ev)
            intent.before?.how = .corrected
            applySteer(ev, &turn)
            turn.planRevised = true
            return .overturned
        }
        if Agenda.revisesPlan(turn.plannedFor, ev) { turn.planRevised = true }
        if !ev.extends(input) && (ev.session == nil || ev.session != input.session) { turn.isFromElsewhere = true }
        applySteer(ev, &turn)
        if isSame && intent.correctedUtterance == ev.utterance { intent.overturned?.words = input.text }
        turn.steered = input
        return .added
    }

    /// Looks whether the sentence is over. The last partial can be the whole sentence, and then no event says so.
    private func noteEnding(_ speech: SpeechState, _ turn: inout Turn) -> Heard {
        if isSettled { return .same }
        let id = intent.held.map(\.utterance) ?? input.utterance
        switch speech.ending(of: id) {
        case .finished?:
            if var ev = intent.held {
                ev.isFinal = true
                return judge(ev, &turn)
            }
            input.isFinal = true
        case .dismissed?:
            return dismiss(&turn)
        case .cutOff?, nil:
            let limit = id != nil && speech.speaking == id ? spokenSentenceLimit : sentenceLimit
            guard ContinuousClock.now - intent.lastWords >= limit else { return .same }
            log(turn.step, .localDecision, "No more words, taking the sentence as finished", input.text)
            intent.held = nil
            input.isFinal = true
            intent.isEndAssumed = true
        }
        return .same
    }

    /// The words were Eva's own voice, noise or somebody else. Puts the goal back to what it was before them.
    private func dismiss(_ turn: inout Turn) -> Heard {
        if intent.held != nil {
            intent.held = nil
            if input.isFinal { return .same }
        }
        guard let before = intent.before, before.utterance == input.utterance else {
            intent.isDismissed = true
            return .overturned
        }
        intent.before = nil
        log(turn.step, .localDecision, "Ignored words that were not meant for Eva", input.text)
        switch before.how {
        case .interrupted:
            intent.isRestoring = true
            transition = .discard
            return .overturned
        case .replaced:
            intent.isRestoring = true
            transition = .replace(before.input)
            return .overturned
        case .merged, .corrected:
            let asked = input.text
            input = before.input
            committedPrefix = before.prefix
            intent.correctedGoal = before.correctedGoal
            turn.steered = nil
            traces.updateGoal(runId, input.text)
            status.update { $0.goal = input.text }
            if before.how == .corrected, let old = intent.overturned {
                // Nothing was wrong, but an action may have been stopped halfway.
                intent.overturned = nil
                intent.effects = old.effects
                recoveryNote = "[INTERRUPTED BY NOISE]: Eva stopped because of speech that was not meant for her. The goal is unchanged. Done so far:\n"
                    + ScreenContent.wrap(old.effects.map { "- \($0.text)" }.joined(separator: "\n"))
                    + "\nCheck the screen and continue without repeating finished work."
            }
            if TypingIntent.words(turn.plannedFor.text) == TypingIntent.words(asked) { turn.planRevised = true }
            return .added
        }
    }

    /// The plan was made from the first words of a sentence that went on differently.
    func isPlanStale(_ turn: Turn) -> Bool {
        !turn.plannedFor.isFinal && TypingIntent.words(turn.plannedFor.text) != TypingIntent.words(input.text)
    }

    /// What runs next is decided from the goal as it is now, without the model.
    func planLocally(_ turn: inout Turn) {
        turn.plannedFor = input
        turn.planRevised = false
        turn.steered = nil
    }

    // MARK: Waiting for the user

    /// Sleeps until something happens. While the user speaks it also looks at the clock.
    func idle() async {
        if isSettled && hub.speech.speaking == nil { return await bell.wait() }
        let timer = bell.ring(after: .milliseconds(100))
        await bell.wait()
        timer.cancel()
    }

    /// Waits until the user has finished speaking. Noise without words never delays longer than twice the limit.
    func settle(_ turn: inout Turn) async -> Heard {
        let start = ContinuousClock.now
        var heard = Heard.same
        while !isStopped {
            switch listen(&turn) {
            case .same: break
            case .added: heard = .added
            case .overturned: return .overturned
            }
            if isQuiet || (isSettled && ContinuousClock.now - max(start, intent.lastWords) >= speechHoldLimit * 2) { break }
            status.update {
                $0.activity = .watching
                $0.statusText = "Listening…"
            }
            await idle()
        }
        return heard
    }

    /// Waits up to `ms` for new words. `.same` when none came.
    func waitForWords(_ ms: Int, _ turn: inout Turn) async -> Heard {
        let deadline = ContinuousClock.now + .milliseconds(ms)
        let timer = bell.ring(after: .milliseconds(ms))
        defer { timer.cancel() }
        while !isStopped {
            let heard = listen(&turn)
            if heard != .same || .now >= deadline { return heard }
            await idle()
        }
        return .same
    }

    // MARK: Running an action

    enum Ran<T> {
        case done(Result<T, Error>)
        case stopped
        /// The user wants something else. The action is over and nothing of the plan may run.
        case overturned
        /// The action ended because of new words that keep the goal.
        case heard
    }

    func permit(_ step: PlannedStep) -> ActionPermit {
        ActionPermit(
            hub, revision: intent.revision, isSettled: isSettled, changesContent: !isHarmless(step.tool, step.args),
            destination: destination(of: step))
    }

    func destination(of step: PlannedStep) -> TypingDestination? {
        TypingDestination(
            step.tool, step.args, on: lastSnap, goal: input.text, aim: intent.aim, pinned: intent.pinned)
    }

    /// Waits for `job` while judging what the user says. `atEnd` gets the result, `nil` if there is none.
    func follow<T>(
        _ job: Job<T>, _ permit: ActionPermit, _ turn: inout Turn, endsOnSpeech: Bool = false,
        atEnd: (Result<T, Error>?) -> Void = { _ in }
    ) async -> Ran<T> {
        intent.running = permit
        func end() {
            atEnd(job.result)
            intent.running = nil
        }
        while true {
            if isStopped {
                permit.revoke()
                await halt(job)
                end()
                return .stopped
            }
            let heard = listen(&turn)
            let isTooLate = !permit.hasBegun && (turn.planRevised || isPlanStale(turn) && isSettled)
            if heard == .overturned || (heard == .added && endsOnSpeech) || (permit.changesContent && isTooLate) {
                permit.revoke()
                await abandon(job)
                end()
                if heard == .overturned {
                    closeCorrection()
                    return .overturned
                }
                return .heard
            }
            if let result = job.result {
                end()
                return .done(result)
            }
            await idle()
        }
    }

    func runTool(
        _ step: PlannedStep, observeAfter: Bool, _ turn: inout Turn, endsOnSpeech: Bool = false
    ) async -> Ran<ExecutedAction> {
        let permit = permit(step), startedAt = Date(), node = target(of: step.tool, step.args).node
        let window = lastSnap?.window
        return await follow(
            startTool(step.tool, step.args, observeAfter: observeAfter, permit), permit, &turn, endsOnSpeech: endsOnSpeech
        ) { result in
            let action = try? result?.get()
            let journal = permit.journal
            if action != nil, let aim = Aim.after(step.tool, step.args, node) { intent.aim = aim }
            guard let effect = Effect(
                step, journal, on: journal.field ?? node, in: window, startedAt: startedAt, summary: action?.summary)
            else { return }
            intent.effects = intent.effects.suffix(11) + [effect]
            intent.effectCount += 1
            if !effect.isFinished {
                memory.noteAction(effect.text)
                checkPassed = false
            } else if effect.changesContent && !permit.isRevoked {
                intent.overturned = nil
            }
        }
    }

    // MARK: Corrections

    /// Moves what was done for the old understanding into the note for the model.
    private func closeCorrection() {
        guard let (goal, ev) = intent.correction else { return }
        intent.correction = nil
        takeBack(goal, ev.text, .corrected, saidAt: hub.speech.onset(of: ev.utterance) ?? ev.timestamp)
        recoveryNote = ""
        // The screen may have changed under the stopped action, and old IDs invite the old mistake.
        if pinnedHwnd == nil { lastSnap = nil }
        log(offset + stepsTaken, .localDecision, "Corrected by the user", "Was: \(goal)\nNow: \(input.text)")
    }

    /// `goal` is over. Tells the next request what was done for it.
    func takeBack(_ goal: String, _ words: String, _ reason: Overturned.Reason, saidAt: Date) {
        intent.overturned = Overturned(
            reason: reason, goal: goal, words: words,
            // A correction of a correction that was not acted on yet.
            effects: (intent.overturned?.effects ?? []) + intent.effects, saidAt: saidAt)
        // Nothing to clean up, and the model need not hear of a goal that is simply over.
        if reason == .abandoned && intent.overturned?.effects.isEmpty == true { intent.overturned = nil }
        intent.effects = []
        intent.correctedGoal = reason == .corrected ? goal : nil
    }

    /// Continues from what the previous run left behind.
    func inheritEffects(from previous: AgentRunOutcome) {
        let isSameSentence = input.utterance != nil && input.utterance == previous.latestInput.utterance
            && input.session == previous.latestInput.session
        if isExplicitCorrection(input.text) && !isSameSentence {
            intent.correctedUtterance = input.utterance
            intent.effects = previous.effects
            takeBack(
                previous.latestInput.text, input.text, .corrected,
                saidAt: hub.speech.onset(of: input.utterance) ?? input.timestamp)
        } else {
            intent.overturned = previous.leftover
            if isSameSentence && !previous.effects.isEmpty {
                intent.effects = previous.effects
                recoveryNote = "[SAME REQUEST, NOW COMPLETE]: Eva already acted on the first part of this sentence (\"\(previous.latestInput.text)\"):\n"
                    + ScreenContent.wrap(previous.effects.map { "- \($0.text)" }.joined(separator: "\n"))
                    + "\nContinue from there. Do not repeat it, and correct what no longer fits the whole sentence."
            }
        }
    }

    /// The part of the prompt about a corrected request.
    func correctionBlock() -> String {
        if let overturned = intent.overturned { return overturned.promptBlock(hint: placeHint()) }
        guard let goal = intent.correctedGoal else { return "" }
        return "[CORRECTED GOAL]: The goal corrects the earlier request \"\(goal)\". Take from that only what the goal leaves open.\n"
            + placeHint()
    }

    /// What "there" or "that" can mean.
    private func placeHint() -> String {
        guard !TypingIntent.words(input.text).filter({ ["there", "here", "that", "this"].contains($0) }).isEmpty,
              let snap = lastSnap, !snap.isExcludedWindow
        else { return "" }
        func line(_ what: String, _ node: UiNode) -> String { "- \(what): \(node.id) \(node.role) \"\(node.name)\"" }
        var lines = intent.pinned.prefix(3).map { line("selected by the user with Eva Lens", $0) }
        let shown = UiSnapshot(window: snap.window, nodes: snap.nodes.filter { !$0.rect.isEmpty })
        if let at = executor.input.raw.pointer(), let node = controls(at: at.x, at.y, shown).first {
            lines.append(line("under the user's pointer", node))
        }
        if let node = snap.nodes.first(where: \.hasFocus) { lines.append(line("has the keyboard", node)) }
        if lines.isEmpty { return "" }
        return "\"There\" or \"that\" in the goal may mean one of these, the first being the most likely. If they do not fit, use the visible control that does:\n"
            + ScreenContent.wrap(lines.joined(separator: "\n")) + "\n"
    }
}
