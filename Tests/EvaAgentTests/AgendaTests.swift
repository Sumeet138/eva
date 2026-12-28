import EvaCore
import Testing
@testable import EvaAgent

@Suite struct AgendaTests {
    private func voice(_ id: UInt64, _ s: String) -> SteerEvent {
        .voiceFinal(s, words: s.splitWhitespace().count).inSession(8).inUtterance(id)
    }

    private func isInterrupt(_ change: Agenda.Change?) -> Bool {
        if case .interrupt = change { true } else { false }
    }

    private func replacement(_ change: Agenda.Change?) -> SteerEvent? {
        if case .replace(let ev) = change { ev } else { nil }
    }

    @Test func distinguishVoiceAndKeyboardInterruptionsFromLiveEdits() {
        let first = voice(1, "draw a house")
        let part = SteerEvent.voicePartial("open my file", delta: "open my file", words: 3).inSession(8).inUtterance(2)
        #expect(isInterrupt(Agenda.route(first, part)))
        #expect(Agenda.route(part, voice(2, "open my file explorer")) == nil)
        #expect(Agenda.route(first, voice(2, "and add a chimney")) == nil)
        #expect(isInterrupt(Agenda.route(first, voice(2, "also open Blender"))))
        #expect(Agenda.route(first, voice(2, "scratch the first task")) == .dropOriginal)
        #expect(Agenda.route(first, voice(2, "make it red")) == nil)
        #expect(Agenda.route(first, voice(2, "Click use proper shapes")) == nil)
        #expect(Agenda.route(first, .domChange("scratch that")) == nil)
        #expect(isInterrupt(Agenda.route(first, .textFinal("Open Calculator", words: 2))))
    }

    @Test func changesReviseThePlanButAddedClausesDoNot() {
        let first = voice(1, "draw a house")
        for text in ["Make it red.", "Okay use blue", "I meant the left one", "But don't send it", "and don't save it"] {
            #expect(Agenda.revisesPlan(first, voice(2, text)), "\(text)")
            #expect(Agenda.route(first, voice(2, text)) == nil, "already handled: \(text)")
        }
        for text in ["and use blue", "Then add a chimney", "also make it red", "with a door", "Okay.", "yes", "continue"] {
            #expect(!Agenda.revisesPlan(first, voice(2, text)), "\(text)")
        }
        // The plan may start on the first words of a sentence. Its ending is not a change.
        let part = SteerEvent.voicePartial("use the pencil", delta: "use the pencil", words: 3)
            .inSession(8).inUtterance(1)
        #expect(!Agenda.revisesPlan(part, voice(1, "use the pencil and draw a house")))
        #expect(!Agenda.revisesPlan(
            first, .voicePartial("make it", delta: "make it", words: 2).inSession(8).inUtterance(2)))
        #expect(Agenda.revisesPlan(first, .textFinal("make it red", words: 3)))
    }

    @Test func russianFollowUpsReachTheRightTask() throws {
        let first = voice(1, "Нарисуй дом")
        for text in ["И добавь трубу", "Сделай его красным", "Да", "Продолжай", "Нарисуй дом."] {
            #expect(Agenda.route(first, voice(2, text)) == nil, "\(text)")
        }
        for text in ["Открой калькулятор", "Также открой Blender", "Не надо закрывать окно"] {
            #expect(isInterrupt(Agenda.route(first, voice(2, text))), "\(text)")
        }
        #expect(Agenda.route(first, voice(2, "Забудь об этом")) == .discard)
        #expect(Agenda.route(first, voice(2, "Отмени предыдущую задачу")) == .dropPrevious)
        #expect(Agenda.route(first, voice(2, "Останови всё")) == .stop)
        let ev = try #require(replacement(Agenda.route(first, voice(2, "Забудь это, открой Paint"))))
        #expect(ev.text == "открой Paint")
        #expect(Agenda.route(voice(1, "Нарисуй"), voice(2, "дом у озера")) == nil)
    }

    @Test func voicePauseBeforeTheSubjectDoesNotPushATask() {
        #expect(Agenda.route(voice(1, "Can you draw a"), voice(2, "car like a")) == nil)
        #expect(Agenda.route(voice(2, "Can you draw a car like a"), voice(3, "Lamborghini")) == nil)
        #expect(!Agenda.unfinishedRequest("Draw a Lamborghini"))
    }

    @Test func correctionsAndSequentialNowCommandsReplaceInsteadOfStackingGhosts() {
        let active = voice(1, "open WhatsApp")
        for cmd in [
            "Okay, now go to LinkedIn",
            "Now can you open Saim chat",
            "I didn't say YouTube, I said WhatsApp",
            "No, not the app in the browser",
            "Go back to Dia",
            "Why did you open Chrome?",
            "Please close this app",
        ] {
            #expect(replacement(Agenda.route(active, voice(2, cmd))) != nil, "expected replace for: \(cmd)")
        }
    }

    @Test func explicitDiscardsDoNotResurrectTheCurrentGoal() throws {
        let first = voice(1, "draw a house")
        for phrase in ["scratch that", "don't do it anymore", "never mind"] {
            #expect(Agenda.route(first, voice(2, phrase)) == .discard)
        }
        #expect(Agenda.route(first, voice(2, "don't do the previous task")) == .dropPrevious)
        #expect(Agenda.route(first, voice(2, "stop everything")) == .stop)
        let ev = try #require(replacement(Agenda.route(first, voice(2, "Scratch that, open Paint"))))
        #expect(ev.text == "open Paint")

        // Filler-prefixed discards with dangling filler tails MUST discard cleanly (never stack zombies!)
        #expect(Agenda.route(first, voice(2, "Okay okay scratch this uh can you")) == .discard)
        #expect(Agenda.route(first, voice(2, "Okay this is good enough")) == .discard)
        let ev2 = try #require(
            replacement(Agenda.route(first, voice(2, "Okay this is good enough can you open my LinkedIn"))))
        #expect(ev2.text == "can you open my LinkedIn")
    }

    @Test func midSentenceScratchThatReplacesOnceThenExtendsWithoutRestarting() throws {
        let orig = SteerEvent.voicePartial("Then on scratch", delta: "Then on scratch", words: 3)
            .inSession(9).inUtterance(4)
        let firstRev = SteerEvent.voicePartial(
            "Then on scratch that, can you? Okay, can you?", delta: "that, can you? Okay, can you?", words: 9)
            .inSession(9).inUtterance(4)
        let active = try #require(replacement(Agenda.route(orig, firstRev)))
        #expect(active.text == "can you? Okay, can you?")

        // Subsequent 3-word partials of the SAME utterance must return nil (extend in place),
        // NOT replace again (which previously cancelled Docs launch for 12 seconds!).
        let nextPart = SteerEvent.voicePartial(
            "Then on scratch that, can you? Okay, can you? Open docs and", delta: "Open docs and", words: 12)
            .inSession(9).inUtterance(4)
        #expect(Agenda.route(active, nextPart) == nil)
    }
}
