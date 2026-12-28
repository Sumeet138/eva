import EvaCore
import Testing
@testable import EvaAgent

@Suite struct GateTests {
    @Test func enforcesGenerationDedupReadinessNavigationWindowAndConsequentialGuards() {
        var gate = ExecutionGate()
        let rev = gate.nextPlanRevision()
        let url: JSONValue = ["url": "https://youtube.com"]

        func check(
            _ seq: UInt64, _ tool: String, _ args: JSONValue, generation: UInt64 = 3, dom: UInt64 = 0,
            ready: Bool = true, bound: WindowBinding? = nil, current: WindowBinding? = nil, authorized: Bool = false
        ) -> GateVerdict {
            gate.checkAndCommit(DispatchCheck(
                key: ActionKey(runId: "r1", planRevision: rev, seq: seq), actionCancelGeneration: generation,
                currentCancelGeneration: 3, actionDomGeneration: dom, providerReady: ready, tool: tool, args: args,
                boundWindow: bound, currentWindow: current, consequentialAuthorized: authorized))
        }

        // 1. Unknown readiness blocks desktop action
        #expect(check(1, "open_url", url, ready: false) == .holdReadinessUnknown)

        // 2. Stale cancel generation is rejected
        #expect(check(1, "open_url", url, generation: 2) == .rejectStaleGeneration(expected: 3, got: 2))

        // 3. Valid navigation commits and raises navigation barrier
        #expect(check(1, "open_url", url) == .allow)

        // 4. Replaying same (runId, planRevision, seq) when final response echoes it is rejected!
        #expect(check(1, "open_url", url) == .rejectDuplicate(ActionKey(runId: "r1", planRevision: rev, seq: 1)))

        // 5. Clicking old element ID e5 before DOM refreshes is blocked by navigation barrier!
        guard case .holdNavigationBarrier = check(2, "click", ["id": "e5"]) else {
            Issue.record("expected the navigation barrier")
            return
        }

        // After DOM refreshes, fresh element click succeeds!
        gate.noteDomRefreshed()
        let dom = gate.domGeneration
        #expect(check(2, "click", ["id": "e5"], dom: dom) == .allow)

        // 6. Window switch blocks sending to the wrong WhatsApp chat!
        let bound = WindowBinding(hwnd: 50, processName: "Dia.exe", title: "Ahmed - WhatsApp")
        let switched = WindowBinding(hwnd: 50, processName: "Dia.exe", title: "Work Group - WhatsApp")
        let send: JSONValue = ["name": "Send"]
        #expect(
            check(3, "click", send, dom: dom, bound: bound, current: switched, authorized: true)
                == .rejectWindowChanged(
                    expected: "Ahmed - WhatsApp (Dia.exe)", actual: "Work Group - WhatsApp (Dia.exe)"))

        // 7. Unauthorized Send is blocked; authorized Send runs ONCE and refuses automatic retry!
        guard case .holdAuthorizationRequired = check(3, "click", send, dom: dom, bound: bound, current: bound) else {
            Issue.record("expected an authorization hold")
            return
        }
        #expect(check(3, "click", send, dom: dom, bound: bound, current: bound, authorized: true) == .allow)

        // Automatic retry on new seq for the exact same Send is blocked as uncertain delivery!
        guard case .holdUncertainDelivery = check(
            4, "click", send, dom: dom, bound: bound, current: bound, authorized: true) else {
            Issue.record("expected an uncertain delivery hold")
            return
        }
    }
}
