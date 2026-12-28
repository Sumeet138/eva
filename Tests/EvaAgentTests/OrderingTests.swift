// Ordering rules. Nothing here reaches the desktop, the microphone or a real model.

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation
import Testing
@testable import EvaAgent

private func node(_ id: String, _ role: String, _ name: String, _ rect: Rect = Rect(), focus: Bool = false) -> UiNode {
    UiNode(id: id, role: role, name: name, rect: rect, hasFocus: focus, isEnabled: true)
}

private let composer = node("e3", "edit", "Type a message", Rect(left: 100, top: 500, right: 700, bottom: 540), focus: true)
private let search = node("e6", "edit", "Search or start a new chat", Rect(left: 10, top: 10, right: 300, bottom: 40))

/// A chat with the cursor in the message field.
private let chat = UiSnapshot(
    window: WindowInfo(hwnd: 7, title: "Ahmed", processName: "Chat", rect: Rect(left: 0, top: 0, right: 900, bottom: 600)),
    nodes: [node("e1", "btn", "Send", Rect(left: 800, top: 500, right: 860, bottom: 540)), composer, search]
        + (11..<24).map { node("e\($0)", "btn", "Item \($0)", Rect(left: 20 * $0, top: 100, right: 20 * $0 + 10, bottom: 120)) })

private let done = #"{"done":"Finished"}"#

private func steps(_ steps: (String, JSONValue)...) -> String {
    (["steps": .array(steps.map { ["tool": .string($0.0), "args": $0.1] })] as JSONValue).jsonString
}

private func words(_ s: String) -> Int { s.splitWhitespace().count }
private func partial(_ s: String, _ utterance: UInt64 = 1) -> SteerEvent {
    .voicePartial(s, delta: s, words: words(s)).inSession(91).inUtterance(utterance)
}
private func final(_ s: String, _ utterance: UInt64 = 1) -> SteerEvent {
    .voiceFinal(s, words: words(s)).inSession(91).inUtterance(utterance)
}

/// The prompt of a request without the escapes of JSON.
private func plain(_ request: String?) -> String {
    (request ?? "").replacingText("\\\"", with: "\"").replacingText("\\/", with: "/").replacingText("\\n", with: "\n")
}

extension Rig {
    fileprivate init(on snap: UiSnapshot, _ answer: @escaping @Sendable (Int) -> String?) throws {
        try self.init(answer)
        show(snap)
    }

    fileprivate func start(
        _ first: SteerEvent, resume: AgentRunOutcome? = nil, keepModel: Bool = false
    ) async throws -> AgentRunOutcome {
        defer { if !keepModel { model.stop() } }
        return try await harness.runWithEvents(first, cfg, resume: resume, hub.subscribe())
    }

    /// Runs `then` once the model was asked `count` times and had time to answer.
    fileprivate func after(request count: Int, _ ms: Int = 150, _ then: @escaping @Sendable (SteeringHub) -> Void) {
        _ = Task { [model, hub] in
            while model.requests.count < count { try await Task.sleep(for: .milliseconds(2)) }
            try await Task.sleep(for: .milliseconds(ms))
            then(hub)
        }
    }

    fileprivate var typed: String { fake.sent.compactMap { $0.strippingPrefix("type ").map { String($0) } }.joined() }

    /// Runs `hook` inside every piece of typed text, with its number.
    fileprivate mutating func onType(_ hook: @escaping @Sendable (SteeringHub, Int) -> Void) {
        let type = harness.executor.input.raw.type, count = Shared(0)
        harness.executor.input.raw.type = { [hub] text in
            try type(text)
            hook(hub, count.with { $0 += 1; return $0 })
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct OrderingStoryTests {
    /// "Search Swapnil" is heard while the cursor is in a message field. The model wants to type at once.
    @Test func halfASentenceTypesNothingAndTheWholeOneGoesToTheSearchField() async throws {
        let rig = try Rig(on: chat) { n in
            switch n {
            case 1: steps(("type_text", ["text": "Swapnil"]))
            case 2: steps(("type_text", ["id": "e6", "text": "Swapnil"]), ("done", ["summary": "Searched"]))
            default: done
            }
        }
        let early = Shared("none")
        rig.after(request: 1) { hub in
            early.with { $0 = rig.fake.sent.joined() }
            hub.send(final("search Swapnil in my chats"))
        }
        let out = try await rig.start(partial("search Swapnil"))
        #expect(out.success, "\(out.summary)")
        #expect(early.with { $0 } == "")
        #expect(rig.typed == "Swapnil")
        #expect(rig.fake.sent.contains("click 7 155,25") && !rig.fake.sent.contains { $0.contains("400,520") })
        #expect(rig.model.requests.count == 2)
    }

    /// The same words, but the sentence is finished and the model still picks the message field.
    @Test func aFinishedSearchIsNotTypedIntoAMessageFieldEither() async throws {
        for args in [["text": "Swapnil"], ["id": "e3", "text": "Swapnil"]] as [JSONValue] {
            let rig = try Rig(on: chat) { n in
                switch n {
                case 1: steps(("type_text", args))
                case 2: steps(("click", ["id": "e6"]), ("type_text", ["text": "Swapnil"]), ("done", ["summary": "Searched"]))
                default: done
                }
            }
            let out = try await rig.start(final("search Swapnil"))
            #expect(out.success, "\(out.summary)")
            #expect(rig.fake.sent == ["click 7 155,25", "window 7 focus", "type Swapnil"])
            let second = plain(rig.model.requests.dropFirst().first)
            #expect(second.contains("the user asked to search") && second.contains("the message field \"Type a message\""))
        }
    }

    /// "Open calculator 25 times 4", of which "Open calculator 25" came first.
    @Test func halfASumIsNotTypedAndTheRunDoesNotEndBeforeTheSentence() async throws {
        let calculator = UiSnapshot(
            window: WindowInfo(hwnd: 7, title: "Calculator", processName: "Calculator"), nodes: chat.nodes.filter { $0.role == "btn" })
        let rig = try Rig(on: calculator) { n in
            switch n {
            case 1: steps(("type_text", ["text": "25"]), ("done", ["summary": "Entered 25"]))
            case 2: steps(("type_text", ["text": "25*4="]), ("done", ["summary": "100"]))
            default: done
            }
        }
        rig.hub.speechBegan(1)
        rig.after(request: 1, 400) { hub in
            hub.send(final("Work out calculator 25×4"))
            hub.speechEnded(1, .finished)
        }
        let out = try await rig.start(partial("Work out calculator 25"))
        #expect(out.success && out.summary == "100", "\(out.summary)")
        #expect(rig.typed == "25*4=" && rig.model.requests.count == 2)
    }

    /// The run was over before the rest of its first sentence came.
    @Test func theRestOfASentenceKnowsWhatWasDoneForItsStart() async throws {
        let rig = try Rig(on: chat) { n in
            n == 1 ? steps(("type_text", ["id": "e3", "text": "25"]), ("done", ["summary": "Typed it"])) : done
        }
        let first = try await rig.start(final("answer Ahmed with 25"), keepModel: true)
        let asked = rig.model.requests.count
        _ = try await rig.start(final("answer Ahmed with 25 times 4"), resume: first)
        let next = plain(rig.model.requests.dropFirst(asked).first)
        #expect(next.contains("[SAME REQUEST, NOW COMPLETE]") && next.contains("typed \"25\""))
    }

    /// Calculator renames "All Clear" to "Clear" once something is typed.
    @Test func theModelSeesTheScreenAsItIsAfterTypingAndAfterAStaleTarget() async throws {
        let typing: (String, JSONValue) = ("type_text", ["id": "e3", "text": "25"])
        for (name, plan, more) in [
            ("typed", steps(typing), nil),
            ("typed, then done, but the user goes on", steps(typing, ("done", ["summary": "Typed"])), final("and look at the list", 2)),
            ("stale", steps(("click", ["id": "e99"]), ("click", ["id": "e11"])), nil),
        ] as [(String, String, SteerEvent?)] {
            var later = chat
            later.nodes[0].name = "Renamed"
            let renamed = later, screen = Shared(chat)
            var rig = try Rig(on: chat) { n in
                // The prompt was made from the old screen already.
                if name == "stale" { screen.with { $0 = renamed } }
                return n == 1 ? plan : done
            }
            rig.harness.desktop.snapshotForeground = { _ in screen.with { $0 } }
            rig.harness.executor.reader?.snapshot = { _ in screen.with { $0 } }
            rig.onType { hub, _ in
                screen.with { $0 = renamed }
                if let more { hub.send(more) }
            }
            _ = try await rig.start(final("answer Ahmed with 25"))
            #expect(plain(rig.model.requests.last).contains("Renamed"), "\(name)")
            #expect(rig.model.requests.count == 2, "\(name)")
        }
    }

    @Test func aCorrectionStopsTheTypingAndTheModelLearnsWhatWasTypedWhere() async throws {
        let text = String(repeating: "Hello Ahmed, how are you? ", count: 20)
        var rig = try Rig(on: chat) { n in
            n == 1 ? steps(
                ("type_text", ["id": "e3", "text": .string(text)]), ("hotkey", ["keys": "tab"]), ("click", ["id": "e12"])) : done
        }
        rig.onType { hub, n in if n == 3 { hub.send(final("no no, search Swapnil there", 2)) } }
        let out = try await rig.start(final("answer Ahmed with a long hello"))
        #expect(out.success, "\(out.summary)")
        #expect(rig.typed == text.scalarPrefix(48))
        #expect(rig.hotkeys == 0 && rig.fake.sent.filter { $0.startsWith("click") } == ["click 7 400,520"])
        #expect(out.latestInput.text == "no no, search Swapnil there" && out.pendingTasks.isEmpty)
        #expect(rig.model.requests.count == 2)
        let second = plain(rig.model.requests.last)
        #expect(second.contains("[CORRECTION]") && second.contains("answer Ahmed with a long hello"))
        #expect(second.contains("typed \"\(text.scalarPrefix(48))\" (48 of 520 characters) in the edit \"Type a message\", window \"Ahmed\" (Chat)"))
        #expect(second.contains("2 more planned step(s) were dropped"))
        #expect(second.contains("FIRST undo") && second.contains("has the keyboard: e3 edit \"Type a message\""))
    }

    /// The task was already over when the user says it was wrong.
    @Test func aCorrectionAfterTheRunStillNamesWhatWasDone() async throws {
        let rig = try Rig(on: chat) { n in
            n == 1 ? steps(("type_text", ["id": "e3", "text": "Swapnil"]), ("done", ["summary": "Typed it"])) : done
        }
        let first = try await rig.start(final("type Swapnil"), keepModel: true)
        #expect(first.success && rig.typed == "Swapnil", "\(first.summary)")
        let sent = rig.fake.sent.count, asked = rig.model.requests.count
        _ = try await rig.start(final("no no, search Swapnil there", 2), resume: first)
        let next = plain(rig.model.requests.dropFirst(asked).first)
        #expect(next.contains("[CORRECTION]") && next.contains("typed \"Swapnil\""), "\(rig.model.requests.count)")
        #expect(rig.fake.sent.count == sent)
    }

    @Test func textLeftByAStoppedTaskIsToldToTheNextOne() async throws {
        var rig = try Rig(on: chat) { n in
            n == 1 ? steps(("type_text", ["id": "e3", "text": .string(String(repeating: "x", count: 100))])) : done
        }
        rig.onType { hub, n in if n == 1 { hub.requestCancel() } }
        let first = try await rig.start(final("answer Ahmed with a line of x"), keepModel: true)
        #expect(first.summary == "Cancelled by user." && rig.typed.count == 16)
        _ = try await rig.start(final("summarise the weekly plan", 2), resume: first)
        let next = plain(rig.model.requests.last)
        #expect(next.contains("[ABANDONED TASK]") && next.contains("(16 of 100 characters)"))
    }
}

@Suite(.timeLimit(.minutes(1))) struct OrderingRaceTests {
    private let goal = "Work through the checklist carefully"

    /// After the gate allowed the step and before the first input. `front` is read in between.
    @Test func aCorrectionBetweenTheGateAndTheInputStopsTheAction() async throws {
        for (tool, args) in [
            ("click", ["id": "e11"]), ("type_text", ["id": "e3", "text": "hi"]), ("hotkey", ["keys": "tab"]),
            ("click", ["x": 5, "y": 5]), ("scroll", ["direction": "down"]), ("drag", ["from_x": 1, "from_y": 1, "to_x": 9, "to_y": 9]),
        ] as [(String, JSONValue)] {
            var rig = try Rig(on: chat) { $0 == 1 ? steps((tool, args), ("hotkey", ["keys": "escape"])) : done }
            let isFirst = AtomicFlag(true)
            let hub = rig.hub
            rig.harness.executor.reader?.front = {
                if isFirst.load() {
                    isFirst.store(false)
                    hub.send(final("no, the other list", 2))
                }
                return chat.window
            }
            let out = try await rig.start(final(goal))
            #expect(!isFirst.load())
            #expect(rig.fake.sent.isEmpty, "\(tool): \(rig.fake.sent)")
            #expect(out.latestInput.text == "no, the other list", "\(tool)")
            #expect(rig.events(out).contains { $0.kind == .toolCall }, "the gate allowed \(tool)")
        }
    }

    /// The correction arrives at any moment. Once it was sent, at most the piece on its way is still typed.
    @Test func nothingStartsAfterACorrectionWhateverTheMoment() async throws {
        let reused = SteeringHub()
        for delay in 0..<200 {
            let hub = delay % 2 == 0 ? reused : SteeringHub()
            let permit = ActionPermit(hub, revision: hub.intentRevision, isSettled: true, changesContent: true)
            let count = Shared(0)
            var input = FakeInput().guarded
            input.permit = permit
            input.raw.type = { _ in
                usleep(50)
                count.with { $0 += 1 }
            }
            let typing = Task.detached { [input] in
                try await offload { try input.type(String(repeating: "a", count: 16 * 4000)) }
            }
            try await Task.sleep(for: .microseconds(delay * 7))
            hub.send(final("no, not there"))
            let atCorrection = count.with { $0 }
            try await Task.sleep(for: .milliseconds(1))
            permit.revoke()
            await #expect(throws: EvaError.self) { try await typing.value }
            #expect(count.with { $0 } <= atCorrection + 1)
        }
    }

    @Test func quickClicksStopAtACorrection() async throws {
        var rig = try Rig(on: chat) { n in
            n == 1 ? steps(("click", ["id": "e11"]), ("click", ["id": "e12"]), ("click", ["id": "e13"]), ("click", ["id": "e14"])) : done
        }
        let click = rig.harness.executor.input.raw.click
        rig.harness.executor.input.raw.click = { [hub = rig.hub] in
            try click($0, $1, $2, $3, $4)
            hub.send(final("not that", 2))
        }
        _ = try await rig.start(final(goal))
        #expect(rig.fake.sent.count == 1)
        #expect(plain(rig.model.requests.last).contains("clicked in the btn \"Item 11\""))
    }

    /// The first step of the reply runs while the rest still arrives, and the correction comes in between.
    @Test func aCorrectionDuringTheReplyDropsTheRestOfIt() async throws {
        let first = #"{"steps":[{"tool":"list_apps","args":{}},"#, rest = #"{"tool":"hotkey","args":{"keys":"tab"}}]}"#
        let rig = try Rig(on: chat) { $0 == 1 ? first + streamBreak + rest : done }
        let events = rig.hub.subscribe()
        _ = Task { [hub = rig.hub, traces = rig.traces] in
            // The notice of a screen change is older than the correction and must not matter.
            while traces.latestRun()?.events.contains(where: { $0.kind == .streamAction }) != true {
                try await Task.sleep(for: .milliseconds(1))
            }
            hub.send(.domChange("+ e12"))
            hub.send(final("no, the other list", 2))
        }
        defer { rig.model.stop() }
        let out = try await rig.harness.runWithEvents(final(goal), rig.cfg, events)
        #expect(rig.hotkeys == 0 && out.latestInput.text == "no, the other list")
    }

    /// "Click attach" is a local command, but it can be the start of "click attachments in the sidebar".
    @Test func aLocalCommandWaitsForTheSentenceToo() async throws {
        let snap = UiSnapshot(window: chat.window, nodes: chat.nodes + [node("e40", "btn", "Attach", Rect(left: 10, top: 500, right: 60, bottom: 540))])
        let rig = try Rig(on: snap) { _ in done }
        let early = Shared(-1)
        rig.hub.speechBegan(1)
        _ = Task { [hub = rig.hub, fake = rig.fake] in
            try await Task.sleep(for: .milliseconds(250))
            early.with { $0 = fake.sent.count }
            hub.speechEnded(1, .finished)
        }
        let out = try await rig.start(partial("click attach"))
        #expect(early.with { $0 } == 0)
        #expect(out.success && rig.fake.sent == ["click 7 35,520"])
    }

    @Test func aLateScreenChangeDoesNotReviveADroppedPlan() async throws {
        var rig = try Rig(on: chat) { n in
            n == 1 ? steps(("type_text", ["id": "e3", "text": .string(String(repeating: "x", count: 64))]), ("click", ["id": "e12"])) : done
        }
        rig.onType { hub, n in
            guard n == 1 else { return }
            hub.send(.domChange("+ e12 btn \"Item 12\""))
            hub.send(final("no no", 2))
            hub.send(.domChange("+ e13 btn \"Item 13\""))
        }
        let out = try await rig.start(final("answer Ahmed with some x"))
        #expect(rig.typed.count == 16)
        #expect(!rig.fake.sent.contains { $0.startsWith("click 7 24") })
        #expect(rig.hub.intentRevision == 1 && out.latestInput.text == "no no")
    }

    @Test func aStepThatNeverStartedCanBePlannedAgain() {
        var gate = ExecutionGate()
        func check(_ seq: UInt64) -> GateVerdict {
            gate.checkAndCommit(DispatchCheck(
                key: ActionKey(runId: "r", planRevision: 1, seq: seq), actionCancelGeneration: 0, currentCancelGeneration: 0,
                actionDomGeneration: 0, providerReady: true, tool: "click", args: ["name": "Send"], boundWindow: nil,
                currentWindow: nil, consequentialAuthorized: true))
        }
        #expect(check(1) == .allow)
        gate.withdraw(ActionKey(runId: "r", planRevision: 1, seq: 1))
        #expect(check(2) == .allow)
        // It was sent now, so it is not sent twice.
        gate.withdraw(ActionKey(runId: "r", planRevision: 1, seq: 1))
        guard case .holdUncertainDelivery = check(3) else { return #expect(Bool(false), "must be held") }
    }
}

@Suite(.timeLimit(.minutes(1))) struct OrderingSpeechTests {
    private let goal = "Work through the checklist carefully"

    @Test func onlyHarmlessStepsRunBeforeTheSentenceIsOver() async throws {
        let rig = try Rig(on: chat) { n in
            n == 1 ? steps(("scroll", ["direction": "down"]), ("click", ["id": "e11"]), ("done", ["summary": "Clicked"])) : done
        }
        let early = Shared<[String]>([])
        rig.after(request: 1, 300) { hub in
            early.with { $0 = rig.fake.sent }
            // The partial was the whole sentence, so no final event follows.
            hub.speechEnded(1, .finished)
        }
        rig.hub.speechBegan(1)
        let out = try await rig.start(partial(goal))
        #expect(out.success, "\(out.summary)")
        #expect(early.with { $0.count } == 1 && early.with { $0.first }?.startsWith("scroll") == true)
        #expect(rig.fake.sent.count == 2 && rig.fake.sent.last?.startsWith("click") == true)
        #expect(rig.model.requests.count == 1)
    }

    @Test func aFirstSoundPausesActionsAndNoiseLetsThemGoOn() async throws {
        let text = String(repeating: "y", count: 160)
        var rig = try Rig(on: chat) { n in n == 1 ? steps(("type_text", ["id": "e3", "text": .string(text)]), ("done", ["summary": "Ok"])) : done }
        let paused = Shared(0)
        rig.onType { hub, n in if n == 2 { hub.speechBegan(5) } }
        let fake = rig.fake
        _ = Task { [hub = rig.hub] in
            while hub.speech.speaking == nil { try await Task.sleep(for: .milliseconds(2)) }
            try await Task.sleep(for: .milliseconds(200))
            paused.with { $0 = fake.sent.filter { $0.startsWith("type") }.count }
            hub.speechEnded(5, .dismissed)
        }
        let out = try await rig.start(final("answer Ahmed with many y"))
        #expect(out.success, "\(out.summary)")
        #expect(paused.with { $0 } == 2)
        #expect(rig.typed == text && rig.model.requests.count == 1)
    }

    @Test func aStuckMicrophoneCannotHoldUpATask() async throws {
        let rig = try Rig(on: chat) { n in n == 1 ? steps(("click", ["id": "e11"]), ("done", ["summary": "Ok"])) : done }
        rig.hub.speechBegan(5)
        let start = ContinuousClock.now
        let out = try await rig.start(final(goal))
        let took = ContinuousClock.now - start
        #expect(out.success && rig.fake.sent.count == 1, "\(out.summary)")
        #expect(took > .seconds(3) && took < .seconds(7), "\(took)")
    }

    @Test func aSentenceWithoutAnEndCountsAsFinishedAfterAWhile() async throws {
        let rig = try Rig(on: chat) { n in n == 1 ? steps(("click", ["id": "e11"]), ("done", ["summary": "Ok"])) : done }
        let start = ContinuousClock.now
        let out = try await rig.start(partial(goal))
        #expect(out.success && rig.fake.sent.count == 1, "\(out.summary)")
        #expect(ContinuousClock.now - start > .seconds(3))
    }

    /// Another person in the room was heard, and the run was changed by the first words already.
    @Test func wordsThatWereNotMeantForEvaAreTakenBack() async throws {
        let rig = try Rig(on: chat, { _ in nil })
        rig.model.stop()
        let model = try FakeModel { $0 == 3 ? done : steps(("click", ["id": .string("e1\($0)")])) }
        defer { model.stop() }
        var cfg = rig.cfg
        cfg.byok.openaiBaseUrl = model.base
        _ = Task { [hub = rig.hub] in
            while model.requests.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            hub.speechBegan(2)
            hub.send(partial("close all the windows now", 2))
            try await Task.sleep(for: .milliseconds(200))
            hub.speechEnded(2, .dismissed)
        }
        let out = try await rig.harness.runWithEvents(final(goal), cfg, rig.hub.subscribe())
        #expect(out.latestInput.text == goal && out.pendingTasks.isEmpty)
        #expect(!plain(model.requests.last).contains("close all the windows"))
    }

    @Test func actuallyWithARequestIsNotSwallowedAsAPause() async throws {
        #expect(asksAfterHold("Actually, search there") && asksAfterHold("wait, first check the second item"))
        for text in ["Wait", "Hold on a second", "wait, don't send it", "Actually"] { #expect(!asksAfterHold(text), "\(text)") }
        let rig = try Rig(on: chat) { _ in done }
        _ = try await rig.start(final("Actually, look at the second item").withSignal(.hold))
        #expect(rig.model.requests.count == 1)
    }
}

@Suite struct OrderingRuleTests {
    private func refusal(
        _ tool: String, _ args: JSONValue, _ goal: String, _ snap: UiSnapshot = chat, aim: Aim? = nil, pinned: [UiNode] = [],
        live: UiNode? = nil
    ) -> String? {
        TypingDestination(tool, args, on: snap, goal: goal, aim: aim, pinned: pinned)?.refusal(live: live)
    }

    @Test func typedTextNeedsAFieldThatFitsTheRequest() {
        let text: JSONValue = ["text": "Swapnil"], paste: JSONValue = ["keys": "cmd+v"]
        // A search never ends up in a message.
        for goal in ["search Swapnil", "no no, search Swapnil there", "can you look up Swapnil", "найди Swapnil", "search Swapnil in the message"] {
            #expect(refusal("type_text", text, goal) != nil, "\(goal)")
            #expect(refusal("type_text", ["id": "e3", "text": "Swapnil"], goal) != nil, "\(goal)")
            #expect(refusal("hotkey", paste, goal) != nil, "\(goal)")
            #expect(refusal("hotkey", ["keys": "enter"], goal) != nil, "\(goal)")
            #expect(refusal("type_text", ["id": "e6", "text": "Swapnil"], goal) == nil, "\(goal)")
            #expect(refusal("type_text", text, goal, aim: .field(search)) == nil, "\(goal)")
            #expect(refusal("type_text", text, goal, aim: .searchShortcut) == nil, "\(goal)")
            #expect(refusal("type_text", text, goal, aim: .searchShortcut, live: composer) != nil, "\(goal)")
            // The user pointed at the message field.
            #expect(refusal("type_text", text, goal, pinned: [composer]) == nil, "\(goal)")
        }
        // Both in one request: the name is searched, the text is written.
        let both = "search Swapnil and message him hello"
        #expect(refusal("type_text", ["id": "e3", "text": "Swapnil"], both) != nil)
        #expect(refusal("type_text", ["id": "e3", "text": "hello"], both) == nil)
        // The user asked to write.
        for goal in ["type Swapnil", "tell Ahmed about Swapnil", "reply with Swapnil", "напиши Swapnil"] {
            #expect(refusal("type_text", text, goal) == nil, "\(goal)")
        }
        // Nobody asked to write, and the step names no field.
        #expect(refusal("type_text", text, "open the second chat") != nil)
        #expect(refusal("type_text", ["id": "e3", "text": "hi"], "open the second chat") == nil)
        #expect(refusal("click", ["id": "e3"], "search Swapnil") == nil)
    }

    @Test func theLiveFocusDecides() {
        // The step names the search field, but the keyboard stayed in the message.
        #expect(refusal("type_text", ["id": "e6", "text": "x"], "search x", live: composer) != nil)
        #expect(refusal("type_text", ["id": "e6", "text": "x"], "search x", live: search) == nil)
        #expect(refusal("type_text", ["text": "x"], "search x", live: search) == nil)
        #expect(refusal("type_text", ["id": "e3", "text": "x"], "write x", live: search) != nil)
    }

    @Test func appsWithoutFieldsStillTakeKeys() {
        let calculator = UiSnapshot(
            window: WindowInfo(hwnd: 3, title: "Calculator", processName: "Calculator"), nodes: [node("e1", "btn", "7")])
        #expect(refusal("type_text", ["text": "12+34", "press_enter": true], "calculate 12+34", calculator) == nil)
        let form = UiSnapshot(window: calculator.window, nodes: [node("e1", "edit", "Name"), node("e2", "edit", "City")])
        #expect(refusal("type_text", ["text": "Nora"], "go on with the list", form) != nil)
        #expect(refusal("type_text", ["text": "Nora"], "fill in Nora", form) == nil)
        #expect(refusal("type_text", ["text": "Nora"], "go on with the list", form, aim: .point) == nil)
    }

    @Test func theFocusIsCheckedAgainWhenTypingStarts() async throws {
        var rig = try Rig(on: chat) { $0 == 1 ? steps(("type_text", ["id": "e6", "text": "Swapnil"])) : done }
        rig.harness.executor.reader?.focused = { composer }
        _ = try await rig.start(final("search Swapnil"))
        #expect(rig.typed.isEmpty)
        #expect(plain(rig.model.requests.last).contains("the keyboard is in the message field \"Type a message\""))
    }

    @Test func noIsAboutTheRunningTask() {
        let active = final("search Swapnil")
        for text in [
            "no", "No.", "no no", "No, no, search Swapnil there", "no no search Swapnil there", "not there", "I meant the other box",
            "there", "in there", "okay no, in the search bar", "that's not it", "wrong field", "Actually, search there",
            "search Swapnil there", "нет, поищи там",
        ] {
            #expect(Agenda.route(active, final(text, 2)) == nil, "\(text)")
            #expect(isExplicitCorrection(text) || repeatsWithPlace(active.text, text), "\(text)")
        }
        for text in ["and add a chimney", "open Spotify", "no problem", "note that down", "yes", "search Nora", "now open Mail"] {
            #expect(!isExplicitCorrection(text) && !repeatsWithPlace(active.text, text), "\(text)")
        }
    }

    @Test func onlyHarmlessToolsAreHarmless() {
        for (tool, args) in [
            ("open_app", ["app": "Notes"]), ("open_url", ["url": "https://youtube.com"]), ("switch_tab", ["target": "x"]),
            ("open_app", ["app": "Notes", "args": ""]), ("inspect", [:]), ("scroll", ["direction": "down"]), ("window_control", ["action": "focus"]), ("screenshot", [:]),
        ] as [(String, JSONValue)] { #expect(isHarmless(tool, args), "\(tool)") }
        for (tool, args) in [
            ("open_app", ["app": "calculator", "args": "25"]),
            ("click", ["id": "e1"]), ("type_text", ["text": "x"]), ("hotkey", ["keys": "pagedown"]), ("toggle", [:]), ("drag", [:]),
            ("clipboard_write", ["text": "x"]), ("window_control", ["action": "close"]), ("open_url", ["url": "https://docs.new"]),
            ("open_url", ["url": "mailto:a@b.c"]), ("snippet", [:]), ("some_new_tool", [:]),
        ] as [(String, JSONValue)] { #expect(!isHarmless(tool, args), "\(tool)") }
    }
}
