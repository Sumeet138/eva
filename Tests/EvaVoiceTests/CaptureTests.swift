import EvaCore
import Foundation
import Testing

@testable import EvaVoice

/// Says `partial` on every feed and `final` when the utterance ends.
private final class FakeTranscriber: Transcriber, @unchecked Sendable {
    var label: String { "Fake STT" }
    var partial = ""
    var final = ""
    private(set) var begun = 0
    private(set) var fed: [Int] = []

    func beginStream() throws { begun += 1 }
    func feed(_ samples: [Float], voiced: Bool) throws -> String {
        fed.append(samples.count)
        return partial
    }
    func finalize() throws -> String { final }
    func reset() {}
}

private let speech = [Float](repeating: 0.05, count: 512)
private let quiet = [Float](repeating: 0, count: 512)

private struct Rig {
    let stt = FakeTranscriber()
    let hub = SteeringHub()
    let shared = VoiceShared(feedbackMode: .silent)
    let events: BroadcastReceiver<SteerEvent>
    let session: ListeningSession

    init() {
        events = hub.subscribe()
        session = ListeningSession(
            transcriber: stt, vad: SimpleVad(silenceMs: 384, frameMs: 32), hub: hub, shared: shared, stride: 3,
            contextualCorrection: true, verifier: SpeakerVerifier(enabled: false, threshold: 0.72, profile: nil),
            clockMs: { 100 })
    }

    func say(_ partial: String, frames: Int = 1) throws {
        stt.partial = partial
        for _ in 0..<frames { try session.process(speech) }
    }

    func pause(final: String) throws {
        stt.final = final
        for _ in 0..<12 { try session.process(quiet) }
    }

    func drain() -> [SteerEvent] {
        var all: [SteerEvent] = []
        while let event = try? events.tryRecv() { all.append(event) }
        return all
    }
}

@Suite struct CaptureTests {
    @Test func naturalStopPhrasesCancelButOtherUsesOfStopDoNot() {
        for text in ["Stop.", "Okay, stop.", "No, wait, stop it!", "Stop please", "stop drawing"] {
            #expect(isCancelCommand(text), "\(text)")
        }
        for text in ["Stop the music", "Don't stop", "Open the bus stop page", "Okay"] {
            #expect(!isCancelCommand(text), "\(text)")
        }
    }

    @Test func confirmationAndStraySpeechDoNotRedirectACommand() {
        #expect(sameTranscript("Like this video.", "like this video"))
        #expect(!sameTranscript("play this video", "pause this video"))
        #expect(isFillerNoise("I."))
        #expect(isFillerNoise("Uh, can you"))
        #expect(isFillerNoise("And you know"))
        #expect(!isFillerNoise("Pause."))
        #expect(!isFillerNoise("Open Google Docs"))
        #expect(isFillerNoise("Ну, эм"))
        #expect(!isFillerNoise("Да."))
        #expect(isCancelCommand("Стоп.") && isCancelCommand("Отмена."))
        // The start of "отмени последнее действие" must not cancel the run.
        #expect(!isCancelCommand("Отмени.") && !isCancelCommand("Отмени последнее действие"))
    }

    // The tests below cover the session with fake engines.

    @Test func partialsSteerThenSilenceFlushesTheFinal() throws {
        let rig = Rig()
        try rig.say("")
        try rig.say("open youtube and go")
        try rig.say("open youtube and go to mrbeast videos")
        try rig.pause(final: "open youtube and go to mrbeast videos")
        let events = rig.drain()
        #expect(events.map(\.text) == [
            "open youtube and", "open youtube and go to mrbeast",
            "open youtube and go to mrbeast videos",
        ])
        #expect(events.map(\.isFinal) == [false, false, true])
        #expect(events.map(\.revision) == [1, 2, 1])
        #expect(Set(events.map(\.session)).count == 1)
        #expect(Set(events.map(\.utterance)).count == 1)
        #expect(events.allSatisfy { $0.speechOnsetMs == 100 })
        #expect(rig.shared.ui.lastHeard == "open youtube and go to mrbeast videos")
        #expect(rig.shared.ui.partialTranscript == "")
        #expect(rig.stt.begun == 1)
    }

    @Test func preSpeechAudioIsReplayedOnceAndSilenceAloneStartsNothing() throws {
        let rig = Rig()
        for _ in 0..<20 { try rig.session.process(quiet) }
        #expect(rig.stt.begun == 0)
        try rig.say("", frames: 2)
        // 14 ring frames including the first voiced one, then the next frame.
        #expect(rig.stt.fed == [14 * 512, 512])
    }

    @Test func aFinalThatMatchesTheSentPartialIsNotSentAgain() throws {
        let rig = Rig()
        try rig.say("")
        try rig.say("open the browser now ")
        try rig.pause(final: "open the browser.")
        let events = rig.drain()
        #expect(events.map(\.text) == ["open the browser"])
    }

    @Test func spokenStopCancelsAndSuppressesTheRestOfTheUtterance() throws {
        let rig = Rig()
        let epoch = rig.hub.cancelEpoch
        try rig.say("")
        try rig.say("stop")
        #expect(rig.hub.cancelEpoch == epoch + 1)
        try rig.say("stop the music right now ")
        try rig.pause(final: "stop the music right now")
        #expect(rig.drain().filter(\.isUserIntent).isEmpty)
    }

    @Test func holdPausesTheHub() throws {
        let rig = Rig()
        try rig.say("")
        try rig.say("wait, not that")
        #expect(rig.hub.isPaused)
        #expect(rig.drain().map(\.signal) == [.hold])
    }

    @Test func confirmationInterceptKeepsSpeechOutOfTheHub() throws {
        let rig = Rig()
        rig.shared.confirmIntercept.store(true)
        try rig.say("")
        try rig.say("yes")
        #expect(rig.shared.confirmTranscript == "yes")
        try rig.pause(final: "Yes.")
        #expect(rig.shared.confirmTranscript == "Yes.")
        #expect(rig.drain().isEmpty)
    }

    @Test func fillerNoiseIsDropped() throws {
        let rig = Rig()
        try rig.say("")
        try rig.pause(final: "Uh.")
        #expect(rig.drain().isEmpty)
        #expect(rig.shared.ui.lastHeard == "")
    }

    @Test func transcriptSegmentsSurviveARecognizerRestart() {
        var t = TranscriptAccumulator()
        t.update("open youtube", segmentEnded: false)
        t.update("Open YouTube.", segmentEnded: true)
        t.update("and", segmentEnded: false)
        #expect(t.text == "Open YouTube. and")
        // A cumulative recognizer must not duplicate the committed words.
        t.update("Open YouTube. and search", segmentEnded: false)
        #expect(t.text == "Open YouTube. and search")
    }

    /// Heard as "Open calculator 25×4 25×4" in a real run.
    @Test func aRecognizerThatStartsAgainAFewWordsBackDuplicatesNothing() {
        for (first, second, whole) in [
            ("Open calculator 25×4", "25×4", "Open calculator 25×4"),
            ("Open calculator 25×4.", "25 times 4", "Open calculator 25×4."),
            ("Open calculator 25×4", "25×4 and copy it", "Open calculator 25×4 and copy it"),
            ("Open calculator", "Open calculator 25×4", "Open calculator 25×4"),
            ("Open YouTube.", "open YouTube, and search", "Open YouTube. and search"),
            // Said twice on purpose.
            ("Call 5 5 5", "5 5 1 2", "Call 5 5 5 5 5 1 2"),
            ("type no", "no", "type no no"),
        ] {
            var t = TranscriptAccumulator()
            t.update(first, segmentEnded: true)
            t.update(second, segmentEnded: false)
            #expect(t.text == whole)
            t.update(second, segmentEnded: true)
            #expect(t.text == whole)
        }
    }

    // MARK: When the user speaks

    @Test func theHubKnowsAboutSpeechBeforeAndAfterTheWords() throws {
        let rig = Rig()
        try rig.say("")
        let id = try #require(rig.hub.speech.speaking)
        #expect(rig.drain().isEmpty)
        try rig.say("open the browser now ")
        try rig.pause(final: "open the browser.")
        #expect(rig.hub.speech.speaking == nil && rig.hub.speech.ending(of: id) == .finished)
        #expect(rig.drain().map(\.utterance) == [id])

        try rig.say("")
        let noise = try #require(rig.hub.speech.speaking)
        try rig.pause(final: "Uh.")
        #expect(noise != id && rig.hub.speech.ending(of: noise) == .dismissed)

        rig.shared.confirmIntercept.store(true)
        try rig.say("")
        #expect(rig.hub.speech.speaking == nil)
    }

    @Test func aShortNoReachesARunningTaskOnly() throws {
        for isRunning in [false, true] {
            for text in ["No.", "No, no!", "In there."] {
                let rig = Rig()
                rig.hub.hasActiveTask = isRunning
                try rig.say("")
                try rig.pause(final: text)
                #expect(rig.drain().map(\.text) == (isRunning ? [text] : []))
            }
        }
    }

    /// The level never drops, as with a fan or music, but no new words come.
    @Test func wordsThatStopEndTheUtteranceEvenInANoisyRoom() throws {
        for (level, limit) in [(Float(0.02), TranscriptStability.quieterLimit), (0.05, TranscriptStability.loudLimit)] {
            let rig = Rig()
            try rig.say("", frames: 5)
            try rig.say("search swapnil in mail ")
            rig.stt.final = "search swapnil in mail please"
            var frames = 0
            while !rig.drain().contains(where: \.isFinal), frames < 900 {
                try rig.session.process([Float](repeating: level, count: 512))
                frames += 1
            }
            #expect(frames == limit)
        }
        // 0.9 s and 1.8 s instead of up to 29 s.
        #expect(TranscriptStability.quieterLimit * 32 == 896 && TranscriptStability.loudLimit * 32 == 1792)
    }

    @Test func aNoisyRoomIsLearnedAndDoesNotKeepEvaWaiting() throws {
        let rig = Rig(), fan = [Float](repeating: 0.012, count: 512), music = [Float](repeating: 0.04, count: 512)
        for _ in 0..<TranscriptStability.wordlessLimit + 1 { try rig.session.process(fan) }
        #expect(rig.stt.begun == 1 && rig.hub.speech.speaking == nil)
        for _ in 0..<200 { try rig.session.process(fan) }
        #expect(rig.stt.begun == 1)
        // Louder than the detector can learn: it listens on, but only words pause Eva.
        for _ in 0..<TranscriptStability.wordlessLimit + 1 { try rig.session.process(music) }
        for _ in 0..<40 {
            try rig.session.process(music)
            #expect(rig.hub.speech.speaking == nil)
        }
        rig.stt.partial = "open the browser now "
        try rig.session.process(music)
        #expect(rig.hub.speech.speaking != nil && rig.drain().count == 1)
    }
}

private final class FakeInput: AudioInput, @unchecked Sendable {
    func start(
        preferredDevice: String?, onChunk: @escaping @Sendable ([Float]) -> Void,
        onStop: @escaping @Sendable () -> Void
    ) throws -> AudioInputInfo {
        AudioInputInfo(deviceName: preferredDevice ?? "Fake Mic", sampleRate: 16_000, channels: 1)
    }
    func stop() {}
}

private func eventually(_ condition: () -> Bool) async throws -> Bool {
    for _ in 0..<500 {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return false
}

private func dependencies(failing: Bool = false) -> VoiceDependencies {
    VoiceDependencies(
        makeTranscriber: { _ in
            if failing { throw EvaError("no engine") }
            return FakeTranscriber()
        },
        makeInput: { FakeInput() },
        speakerProfilePath: FileManager.default.temporaryDirectory.appending(path: "eva-no-profile.json"))
}

@Suite struct VoiceEngineTests {
    @Test func listensMutesSwitchesDeviceAndUnloadsWhenIdle() async throws {
        var config = VoiceConfig()
        config.alwaysListening = true
        config.inputDevice = nil
        config.idleUnloadSecs = 1
        let engine = VoiceEngine.start(config, hub: SteeringHub(), dependencies: dependencies())
        defer { engine.shutdown() }

        #expect(try await eventually { engine.uiState.listening && engine.uiState.micName == "Fake Mic" })
        engine.setInputDevice("Other Mic")
        #expect(try await eventually { engine.uiState.micName == "Other Mic" })
        #expect(engine.isListening)
        #expect(!engine.toggleListening())
        #expect(try await eventually { !engine.uiState.listening })
        #expect(try await eventually { engine.uiState.unloadedIdle })
        #expect(engine.uiState.backendLabel == "Fake STT · Standby (unloaded)")
        engine.startListening()
        #expect(try await eventually { engine.uiState.listening && !engine.uiState.unloadedIdle })
    }

    @Test func withoutASpeechEngineItStaysInTextMode() async throws {
        let engine = VoiceEngine.start(VoiceConfig(), hub: SteeringHub(), dependencies: dependencies(failing: true))
        defer { engine.shutdown() }
        #expect(try await eventually { engine.uiState.lastError == "no engine" })
        #expect(!engine.uiState.ready)
        engine.startListening()
        #expect(try await eventually { !engine.isListening })
    }
}
