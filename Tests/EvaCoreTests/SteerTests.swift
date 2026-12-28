import Foundation
import Testing
@testable import EvaCore

@Suite struct SteerTests {
    @Test func stopWakesWaitersAndInvalidatesOlderSpeech() throws {
        let hub = SteeringHub()
        let rx = hub.subscribe()
        let before = hub.cancelEpoch
        hub.requestCancel()
        #expect(try #require(try rx.tryRecv()).isUserIntent == false)
        hub.resetForRun()
        #expect(!hub.isCancelled)
        #expect(before != hub.cancelEpoch)
    }

    @Test func continuationsExcludeCorrectionsAndFreshUtterances() {
        let first = SteerEvent.voicePartial("Open YouTube and", delta: "Open YouTube and", words: 3)
            .inSession(1).inUtterance(2)
        let more = SteerEvent.voiceFinal("open youtube and search", words: 4).inSession(1).inUtterance(2)
        #expect(more.extends(first))
        #expect(!more.inUtterance(3).extends(first))
        #expect(!SteerEvent.voiceFinal("Open Spotify and search", words: 4)
            .inSession(1).inUtterance(2).extends(first))
    }

    @Test func provisionalRevisionReplacesTailWithoutErasingStablePrefix() {
        var ev = SteerEvent.voicePartial("Open YouTube", delta: "Open YouTube", words: 2)
            .inSession(1)
            .inUtterance(4)
            .withPrefixTail("Open YouTube.", "find Niko")
        ev.applyProvisionalRevision("find Niko Omilana", revision: 2, isFinal: false)
        #expect(ev.revision == 2)
        #expect(ev.stablePrefix == "Open YouTube.")
        #expect(ev.provisionalTail == "find Niko Omilana")
        #expect(ev.text == "Open YouTube. find Niko Omilana")
        #expect(!ev.isFinal)

        ev.applyProvisionalRevision("find Niko Omilana's most popular video", revision: 3, isFinal: true)
        #expect(ev.isFinal)
        #expect(ev.provisionalTail.isEmpty)
        #expect(ev.text == "Open YouTube. find Niko Omilana's most popular video")
        #expect(ControlPriority.emergencyStop < ControlPriority.correctionOrHold)
        #expect(ControlPriority.desktopExecution < ControlPriority.visualCapture)
    }

    // MARK: Channels

    @Test(.timeLimit(.minutes(1))) func cancelledResolvesOnStopAndOnTaskCancellation() async throws {
        let hub = SteeringHub()
        let waiters = (0..<20).map { _ in Task { await hub.cancelled() } }
        try await Task.sleep(for: .milliseconds(20))
        hub.requestCancel()
        for w in waiters { await w.value }
        await hub.cancelled()

        hub.resetForRun()
        let abandoned = Task { await hub.cancelled() }
        try await Task.sleep(for: .milliseconds(20))
        abandoned.cancel()
        await abandoned.value
        #expect(!hub.isCancelled)
    }

    @Test(.timeLimit(.minutes(1))) func broadcastReportsLagThenClosing() async throws {
        var tx: BroadcastSender<Int>? = BroadcastSender(capacity: 4)
        let rx = try #require(tx?.subscribe())
        for i in 0..<6 { tx?.send(i) }
        #expect(throws: BroadcastError.lagged(2)) { try rx.tryRecv() }
        #expect(try await rx.recv() == 2)
        for i in 3..<6 { #expect(await rx.next() == i) }
        #expect(try rx.tryRecv() == nil)

        let waiting = Task { try await rx.recv() }
        try await Task.sleep(for: .milliseconds(20))
        tx?.send(9)
        #expect(try await waiting.value == 9)

        let stopped = Task { try await rx.recv() }
        try await Task.sleep(for: .milliseconds(20))
        stopped.cancel()
        await #expect(throws: CancellationError.self) { try await stopped.value }

        tx?.send(10)
        tx = nil
        #expect(try await rx.recv() == 10, "a cancelled wait loses no message")
        await #expect(throws: BroadcastError.closed) { try await rx.recv() }
    }

    @Test func eventsUseSerdeNames() throws {
        let ev = SteerEvent.voiceFinal("hi", words: 1).withSignal(.appendDependency)
        let json = try JSONValue(encoding: ev)
        #expect(json["source"] == "voice_final" && json["signal"] == "append_dependency")
        #expect(json["delta"] == .null && json["provisional_tail"] == nil)
        #expect(try JSONValue(encoding: ControlPriority.uiaUpdate) == "UiaUpdate")
        let old: SteerEvent = try JSONValue(parsing: """
            {"source": "text_final", "text": "a", "delta": null, "word_count": 1, "is_final": true,
             "timestamp": "2026-12-28T06:48:05.900733Z"}
            """).decode()
        #expect(old.signal == .speech && old.revision == 0)
        #expect(Timestamp.string(old.timestamp) == "2026-12-28T06:48:05.900733Z")
    }
}

/// One timeline for everything the user says.
@Suite struct IntentTimelineTests {
    @Test func onlyTheUserMovesTheRevision() {
        let hub = SteeringHub()
        hub.send(.voicePartial("open", delta: "open", words: 1))
        #expect(hub.intentRevision == 1)
        hub.send(.domChange("+ button"))
        hub.requestCancel()
        #expect(hub.intentRevision == 1)
        hub.send(.voiceFinal("open notes", words: 2))
        #expect(hub.intentRevision == 2)
    }

    /// Whoever sees a revision can already read all its events, and every receiver sees the same order.
    @Test func theRevisionNeverRunsAheadOfTheEvents() async {
        let hub = SteeringHub(), receivers = [hub.subscribe(), hub.subscribe()]
        let senders = (0..<4).map { sender in
            Task.detached {
                for i in 0..<50 { hub.send(.voiceFinal("\(sender) \(i)", words: 2)) }
            }
        }
        var texts: [[String]] = [[], []]
        while texts[0].count < 200 {
            let revision = hub.intentRevision
            while let ev = try? receivers[0].tryRecv() { texts[0].append(ev.text) }
            #expect(texts[0].count >= Int(revision))
            await Task.yield()
        }
        for sender in senders { await sender.value }
        while let ev = try? receivers[1].tryRecv() { texts[1].append(ev.text) }
        #expect(texts[0] == texts[1])
    }

    @Test func speechHoldsActionsForALimitedTime() async throws {
        let hub = SteeringHub(), began = Date(timeIntervalSince1970: 5)
        #expect(!hub.speech.holdsActions(limit: .seconds(4)))
        hub.speechBegan(3, at: began)
        #expect(hub.speech.holdsActions(limit: .seconds(4)) && hub.speech.ending(of: 3) == nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!hub.speech.holdsActions(limit: .milliseconds(20)))
        hub.speechEnded(3, .dismissed)
        #expect(hub.speech.speaking == nil && hub.speech.ending(of: 3) == .dismissed)
        #expect(hub.speech.onset(of: 3) == began && !hub.speech.holdsActions(limit: .seconds(4)))
        // The end of an older utterance does not end the current one.
        hub.speechBegan(4)
        hub.speechEnded(3, .finished)
        #expect(hub.speech.speaking == 4)
    }
}
