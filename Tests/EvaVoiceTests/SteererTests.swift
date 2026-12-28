import EvaCore
import Testing

@testable import EvaVoice

private func isEmit(_ d: SteerDecision, words: Int? = nil, initial: Bool? = nil) -> Bool {
    guard case .emitPartial(_, _, let count, let isInitial) = d else { return false }
    return (words == nil || words == count) && (initial == nil || initial == isInitial)
}

@Suite struct SteererTests {
    @Test func waitForTheTargetBeforeDiscardingATask() {
        var s = IncrementalWordSteerer(stride: 3)
        for text in ["don't do the ", "don't do the previous task ", "scratch that and "] {
            #expect(s.onPartial(text, requireWordBoundary: true) == .none)
        }
        let final = s.onFinal("don't do the previous task")
        guard case .finalize = final else {
            Issue.record("\(final)")
            return
        }
    }

    @Test func skipsPureFillerInitialPartialAndFiresOnFirstRealWord() {
        var s = IncrementalWordSteerer(stride: 3)
        for text in [
            "Uh, can you", "And you know", "And put this ", "Can you go ", "No one or ",
            // Bare objectless verb waits 1 word for target ("Can you open" -> waits for "Paint")!
            "Can you open ", "But can you open ", "Cool so can ", "Oh, can you ", "Okay, cool, cool. ",
            // Subword "Do" is held until the next word starts ("Docs and")!
            "Open Google Do",
        ] {
            #expect(s.onPartial(text, requireWordBoundary: false) == .none, "\(text)")
        }
        let d = s.onPartial("Uh, can you open YouTube and", requireWordBoundary: false)
        #expect(isEmit(d, words: 5, initial: true))

        // Drawing command fires immediately once real shape word appears!
        var s2 = IncrementalWordSteerer(stride: 3)
        #expect(s2.onPartial("And put this ", requireWordBoundary: false) == .none)
        let d2 = s2.onPartial("And put this inside a circle ", requireWordBoundary: false)
        #expect(isEmit(d2, words: 6, initial: true))
    }

    @Test func unevenDecoderBurstsKeepThreeWordBoundaries() {
        var s = IncrementalWordSteerer(stride: 3)
        var parts: [String] = []
        for text in ["Open", "Open YouTube and go to", "Open YouTube and go to his channel and find music"] {
            while case .emitPartial(_, let delta, let count, _) = s.onPartial(text, requireWordBoundary: false) {
                parts.append("\(count):\(delta)")
            }
        }
        #expect(parts == ["3:Open YouTube and", "6:go to his", "9:channel and find"])
        let final = s.onFinal("Open YouTube and go to his channel and find music")
        guard case .finalize(_, let delta?, _, _) = final else {
            Issue.record("\(final)")
            return
        }
        #expect(delta == "music")
    }

    @Test func steersEveryThreeWordsLikeOpenYoutubeAndGoToMrbeast() {
        var s = IncrementalWordSteerer(stride: 3)
        #expect(s.onPartial("open", requireWordBoundary: false) == .none)
        #expect(s.onPartial("open youtube", requireWordBoundary: false) == .none)
        // Without trailing word/punctuation, "and" may still be a subword stem -> waits for next token
        #expect(s.onPartial("open youtube and", requireWordBoundary: false) == .none)

        let d1 = s.onPartial("open youtube and go", requireWordBoundary: false)
        #expect(d1 == .emitPartial(full: "open youtube and", delta: "open youtube and", wordCount: 3, isInitial: true))

        #expect(s.onPartial("open youtube and go to", requireWordBoundary: false) == .none)
        #expect(s.onPartial("open youtube and go to mrbeast", requireWordBoundary: false) == .none)

        let d2 = s.onPartial("open youtube and go to mrbeast videos", requireWordBoundary: false)
        #expect(d2 == .emitPartial(
            full: "open youtube and go to mrbeast", delta: "go to mrbeast", wordCount: 6, isInitial: false))

        let fin = s.onFinal("open youtube and go to mrbeast videos")
        #expect(fin == .finalize(
            full: "open youtube and go to mrbeast videos", delta: "videos", wordCount: 7, isInitial: false))
    }

    @Test func enterConfirmsOnceButASecondCommandStillRuns() {
        var s = IncrementalWordSteerer(stride: 3)
        _ = s.onPartial("open the browser ", requireWordBoundary: true)
        #expect(s.onFinal("open the browser") == .none)
        let second = s.onFinal("open the browser")
        guard case .finalize(_, _, _, let isInitial) = second else {
            Issue.record("\(second)")
            return
        }
        #expect(isInitial)
    }

    @Test func russianSpeechFollowsTheSamePolicy() {
        let cases: [(String, SteerSignal)] = [
            ("Стоп.", .stop),
            ("Подожди, не то", .hold),
            ("А потом открой WhatsApp", .appendDependency),
            ("Пока грузится, открой Spotify", .parallelPrep),
            ("Ну, можешь", .prepareSession),
            ("Можешь открыть... открой", .speech),
            ("Открой", .prepareSession),
            ("Открой калькулятор.", .directLocal),
            ("Прокрути вниз.", .directLocal),
            ("Открой настройки.", .speech),
            ("Нарисуй дом", .speech),
        ]
        for (text, signal) in cases {
            #expect(classifySpeechSignal(text) == signal, "\(text)")
        }
        var s = IncrementalWordSteerer(stride: 3)
        #expect(s.onPartial("Забудь предыдущую задачу, ", requireWordBoundary: false) == .none)
        #expect(s.onPartial("Не надо закрывать окно ", requireWordBoundary: false) == .none)
        // The model still gets the original words.
        let d = s.onPartial("Нарисуй дом с красной ", requireWordBoundary: false)
        guard case .emitPartial(let full, _, _, _) = d else {
            Issue.record("\(d)")
            return
        }
        #expect(full == "Нарисуй дом с")
    }

    @Test func typingModeWaitsForWordBoundary() {
        var s = IncrementalWordSteerer(stride: 3)
        // "open youtube an" has only 2 complete words until space is pressed
        #expect(s.onPartial("open youtube an", requireWordBoundary: true) == .none)
        let d = s.onPartial("open youtube and ", requireWordBoundary: true)
        #expect(isEmit(d, words: 3))
    }

    @Test func adaptivePolicyHandlesStopHoldFillerPrepTwoWordLaunchAndDependencies() {
        var s = IncrementalWordSteerer(stride: 3)
        // Filler triggers PrepareSession once without spending a planning turn
        let (d0, sig0) = s.onPartialAdaptive("Uh, can you ", requireWordBoundary: false)
        #expect(sig0 == .prepareSession)
        if case .prepareSession = d0 {} else { Issue.record("\(d0)") }
        // Second filler update coalesces cleanly
        let (d0b, _) = s.onPartialAdaptive("Uh, can you please ", requireWordBoundary: false)
        #expect(d0b == .none)

        // Complete 2-word local command dispatches BEFORE 3 words once boundary arrives!
        var s2 = IncrementalWordSteerer(stride: 3)
        let (d1, sig1) = s2.onPartialAdaptive("Open Calculator.", requireWordBoundary: false)
        #expect(sig1 == .directLocal)
        #expect(isEmit(d1, words: 2, initial: true))

        // Stop & Hold bypass word stride immediately
        #expect(classifySpeechSignal("Stop") == .stop)
        #expect(classifySpeechSignal("Wait, pause it") == .hold)
        #expect(classifySpeechSignal("Actually use Chrome") == .hold)
        #expect(classifySpeechSignal("And then open WhatsApp") == .appendDependency)
        #expect(classifySpeechSignal("While that loads open Spotify") == .parallelPrep)

        // Conversational filler before scratch/discard or incomplete clause starters must NOT fire premature partials!
        var s3 = IncrementalWordSteerer(stride: 3)
        #expect(s3.onPartial("Okay okay scratch this ", requireWordBoundary: false) == .none)
        #expect(s3.onPartial("Make sure the ", requireWordBoundary: false) == .none)
        #expect(s3.onPartial("Okay now built ", requireWordBoundary: false) == .none)
        #expect(isEmit(s3.onPartial("Okay now built two boxes ", requireWordBoundary: false)))
    }

    @Test func dormantWakeGuardDistinguishesDirectAddressFromSideTalk() {
        #expect(classifyDormantWake("Eva, open YouTube", wakeWord: "eva") == .direct(command: "open YouTube"))
        #expect(classifyDormantWake("Hey Eva pause the video", wakeWord: "eva") == .direct(command: "pause the video"))
        #expect(classifyDormantWake("Hey Eva.", wakeWord: "eva") == .ambiguousBare)
        // Side talk & third-person references stay dormant!
        for side in [
            "push the Eva repo to GitHub",
            "this is Eva running",
            "Eva is really fast now",
            "Eva branch has twenty commits",
            "what about Eva",
        ] {
            #expect(classifyDormantWake(side, wakeWord: "eva") == .none, "should ignore side talk: \(side)")
        }
    }
}
