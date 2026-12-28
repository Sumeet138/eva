import Foundation
import Testing

@testable import EvaDesktop

@Suite struct DoubleEscTests {
    @Test func theFirstPressFreezesAndTheSecondWithinASecondStops() {
        var esc = DoubleEsc()
        #expect(esc.keyDown(nowMs: 1000) == .freeze)
        #expect(esc.isFrozen(nowMs: 1001))
        esc.keyUp()
        #expect(esc.keyDown(nowMs: 1300) == .stop)
        #expect(!esc.isFrozen(nowMs: 1301))
    }

    @Test func aSecondPressAfterTheWindowStartsAgain() {
        var esc = DoubleEsc()
        #expect(esc.keyDown(nowMs: 0) == .freeze)
        esc.keyUp()
        #expect(esc.isFrozen(nowMs: 1000))
        #expect(!esc.isFrozen(nowMs: 1001))
        #expect(esc.keyDown(nowMs: 1001) == .freeze)
        esc.keyUp()
        #expect(esc.keyDown(nowMs: 2001) == .stop)
    }

    @Test func aHeldKeyIsOnePress() {
        var esc = DoubleEsc()
        #expect(esc.keyDown(nowMs: 0) == .freeze)
        // The repeats of a held key, and the key poll seeing it still down.
        for at in stride(from: UInt64(100), to: 900, by: 80) {
            #expect(esc.keyDown(nowMs: at, isRepeat: true) == .none)
            #expect(esc.keyDown(nowMs: at + 1) == .none)
        }
        esc.keyUp()
        #expect(esc.keyDown(nowMs: 950) == .stop)
    }

    @Test func theTapAndThePollReportingOnePressCountOnce() {
        var esc = DoubleEsc()
        #expect(esc.keyDown(nowMs: 500) == .freeze)
        esc.keyUp()
        // The poll took its look before the key came up, and reports it just after.
        #expect(esc.keyDown(nowMs: 512) == .none)
        esc.keyUp()
        #expect(esc.keyDown(nowMs: 700) == .stop)
    }

    @Test func evasOwnEscNeverCounts() {
        var esc = DoubleEsc()
        #expect(esc.keyDown(nowMs: 0, synthetic: true) == .none)
        #expect(!esc.isFrozen(nowMs: 1))
        #expect(esc.keyDown(nowMs: 100) == .freeze)
        esc.keyUp()
        #expect(esc.keyDown(nowMs: 200, synthetic: true) == .none)
        #expect(esc.keyDown(nowMs: 300) == .stop)
    }
}

@Suite struct InputArbiterTests {
    @Test func aBumpedDeskDoesNotTakeControl() {
        var arbiter = InputArbiter()
        #expect(arbiter.mouseMoved(dx: 3, dy: 4, nowMs: 0) == .none)
        #expect(arbiter.mouseMoved(dx: 3, dy: 4, nowMs: 50) == .none)
        // A new window: the earlier movement no longer counts.
        #expect(arbiter.mouseMoved(dx: 3, dy: 4, nowMs: 400) == .none)
        #expect(arbiter.owner == .agent)
        #expect(arbiter.mayPost(nowMs: 401).allowed)
    }

    @Test func movingThePointerPausesEvaUntilItRests() {
        var arbiter = InputArbiter()
        #expect(arbiter.mouseMoved(dx: 6, dy: 8, nowMs: 0) == .none)
        #expect(arbiter.mouseMoved(dx: 6, dy: 8, nowMs: 20) == .userTookControl(reason: "pointer moved"))
        #expect(!arbiter.mayPost(nowMs: 21).allowed)
        // Still moving, even slowly.
        #expect(arbiter.mouseMoved(dx: 1, dy: 0, nowMs: 600) == .none)
        #expect(!arbiter.mayPost(nowMs: 1299).allowed)
        #expect(arbiter.settle(nowMs: 1299) == .none)
        #expect(arbiter.mayPost(nowMs: 1300).allowed)
        #expect(arbiter.settle(nowMs: 1300) == .agentResumed(reason: "pointer at rest"))
        #expect(arbiter.owner == .agent)
    }

    @Test func aClickKeyOrScrollHoldsUntilHandedBack() {
        for action in [InputArbiter.Action.click, .key, .scroll] {
            var arbiter = InputArbiter()
            #expect(arbiter.acted(action, nowMs: 0) == .userTookControl(reason: action.rawValue))
            #expect(!arbiter.mayPost(nowMs: 60_000).allowed)
            #expect(arbiter.settle(nowMs: 60_000) == .none)
            #expect(arbiter.resume() == .agentResumed(reason: "handed back"))
            #expect(arbiter.mayPost(nowMs: 60_001).allowed)
        }
    }

    @Test func aClickDuringPointerMovementNeedsHandingBackToo() {
        var arbiter = InputArbiter()
        _ = arbiter.mouseMoved(dx: 30, dy: 0, nowMs: 0)
        #expect(arbiter.acted(.click, nowMs: 100) == .none)
        #expect(!arbiter.mayPost(nowMs: 10_000).allowed)
    }

    @Test func inputMeantForEvaIsNotTakingOver() {
        var arbiter = InputArbiter()
        #expect(arbiter.acted(.key, nowMs: 0, exempt: true) == .none)
        #expect(arbiter.acted(.click, nowMs: 0, exempt: true) == .none)
        #expect(arbiter.mouseMoved(dx: 500, dy: 0, nowMs: 0, exempt: true) == .none)
        #expect(arbiter.owner == .agent)
        #expect(arbiter.resume() == .none)
    }

    /// A small generator, so a failing schedule can be run again from its seed.
    private struct Random {
        var state: UInt64
        mutating func next(_ count: UInt64) -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (state >> 33) % count
        }
    }

    @Test func noScheduleOfInputLetsEvaActWhileTheUserHasControl() {
        for seed in UInt64(1)...400 {
            var random = Random(state: seed)
            var arbiter = InputArbiter()
            var now: UInt64 = 0
            // What the rules say, kept apart from the arbiter.
            var heldByAction = false
            var lastInput: UInt64?
            for _ in 0..<300 {
                now += random.next(400)
                switch random.next(6) {
                case 0:
                    _ = arbiter.mouseMoved(dx: Double(random.next(40)), dy: 0, nowMs: now)
                    // Movement counts once the user has control, however small.
                    if arbiter.owner == .user { lastInput = now }
                case 1, 2:
                    _ = arbiter.acted([.click, .key, .scroll][Int(random.next(3))], nowMs: now)
                    heldByAction = true
                    lastInput = now
                case 3:
                    _ = arbiter.resume()
                    heldByAction = false
                    lastInput = nil
                case 4:
                    if arbiter.settle(nowMs: now) != .none { lastInput = nil }
                default:
                    break
                }
                let allowed = arbiter.mayPost(nowMs: now).allowed
                if heldByAction {
                    #expect(!allowed, "seed \(seed): input allowed after a click, key or scroll")
                } else if arbiter.owner == .user, let lastInput {
                    #expect(allowed == (now - lastInput >= InputArbiter.quietMs), "seed \(seed) at \(now)")
                } else {
                    #expect(allowed, "seed \(seed): Eva held back with nobody at the mouse")
                }
            }
        }
    }
}

@Suite struct InputOwnershipTests {
    private func running() -> InputOwnership {
        let ownership = InputOwnership()
        ownership.setEnabled(true)
        ownership.beginRun()
        return ownership
    }

    @Test func offOrBetweenTasksNothingIsHeld() {
        let off = InputOwnership()
        off.beginRun()
        off.note(.click, nowMs: 0)
        #expect(off.mayPost(nowMs: 1).allowed)
        #expect(off.escapePolled(down: true, synthetic: false, nowMs: 2) == .none)

        let idle = InputOwnership()
        idle.setEnabled(true)
        idle.note(.click, nowMs: 0)
        #expect(idle.mayPost(nowMs: 1).allowed)
    }

    @Test func aClickHoldsEvaAndTheShortcutHandsBack() {
        let ownership = running()
        ownership.note(.click, nowMs: 0)
        #expect(!ownership.mayPost(nowMs: 5000).allowed)
        ownership.note(.handBack, nowMs: 5001)
        #expect(ownership.mayPost(nowMs: 5002).allowed)
    }

    @Test func aNewTaskStartsWithEvaInControl() {
        let ownership = running()
        ownership.note(.key(code: 0, isRepeat: false), nowMs: 0)
        #expect(!ownership.mayPost(nowMs: 1).allowed)
        ownership.endRun()
        ownership.beginRun()
        #expect(ownership.mayPost(nowMs: 2).allowed)
    }

    @Test func oneEscFreezesAndIsThenAnOrdinaryKeyAndTwoStop() {
        let ownership = running()
        #expect(ownership.note(.key(code: 53, isRepeat: false), nowMs: 0) == .freeze)
        #expect(ownership.mayPost(nowMs: 10).reason == "Esc was pressed")
        ownership.note(.keyUp(code: 53), nowMs: 60)
        // The same press seen by the key poll.
        #expect(ownership.escapePolled(down: false, synthetic: false, nowMs: 70) == .none)
        // After the window the press is a key like any other: Eva waits to be handed control.
        #expect(!ownership.mayPost(nowMs: 2000).allowed)
        ownership.note(.handBack, nowMs: 2100)
        #expect(ownership.mayPost(nowMs: 2101).allowed)

        #expect(ownership.note(.key(code: 53, isRepeat: false), nowMs: 3000) == .freeze)
        ownership.note(.keyUp(code: 53), nowMs: 3050)
        #expect(ownership.note(.key(code: 53, isRepeat: false), nowMs: 3400) == .stop)
    }

    @Test func twoPressesSeenOnlyByTheKeyPollStillStop() {
        let ownership = running()
        #expect(ownership.escapePolled(down: true, synthetic: false, nowMs: 0) == .freeze)
        #expect(ownership.escapePolled(down: true, synthetic: false, nowMs: 16) == .none)
        #expect(ownership.escapePolled(down: false, synthetic: false, nowMs: 80) == .none)
        #expect(ownership.escapePolled(down: true, synthetic: true, nowMs: 200) == .none)
        #expect(ownership.escapePolled(down: false, synthetic: false, nowMs: 230) == .none)
        #expect(ownership.escapePolled(down: true, synthetic: false, nowMs: 400) == .stop)
    }

    @Test func anEscWhileTheConfirmCardIsOpenFreezesButDoesNotTakeControl() {
        let ownership = running()
        #expect(ownership.note(.key(code: 53, isRepeat: false), exempt: true, nowMs: 0) == .freeze)
        #expect(!ownership.mayPost(nowMs: 500).allowed)
        #expect(ownership.mayPost(nowMs: 1001).allowed)
    }

    @Test func changesOfOwnerAreReported() {
        let ownership = running()
        let seen = Seen()
        ownership.observe { seen.add($0) }
        ownership.note(.moved(dx: 40, dy: 0), nowMs: 0)
        _ = ownership.mayPost(nowMs: 100)
        _ = ownership.mayPost(nowMs: 800)
        #expect(seen.all == [.userTookControl(reason: "pointer moved"), .agentResumed(reason: "pointer at rest")])
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [InputArbiter.Transition] = []
    func add(_ change: InputArbiter.Transition) { lock.withLock { changes.append(change) } }
    var all: [InputArbiter.Transition] { lock.withLock { changes } }
}
