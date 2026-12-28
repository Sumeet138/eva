import AppKit
import EvaCore
import EvaVoice
import Testing
@testable import EvaApp

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let camera = NotchHousing(width: 179, height: 32, hasCamera: true)

private func input(_ change: (inout NotchInput) -> Void = { _ in }) -> NotchInput {
    var input = NotchInput()
    change(&input)
    return input
}

private func shown(at time: Date = now, _ change: (inout NotchInput) -> Void = { _ in }) -> NotchPresentation {
    NotchPresentation(input(change), housing: camera, now: time)
}

private func reply(_ text: String, at date: Date? = now) -> NotchStatus {
    var status = NotchStatus()
    status.outputText = text
    status.outputUpdatedAt = date
    return status
}

private func running(_ activity: NotchActivity) -> NotchStatus {
    var status = NotchStatus()
    status.running = true
    status.activity = activity
    return status
}

// MARK: Core behaviour

@Test func actionTitleHoldsThroughABurstAndGoesAway() {
    func title(sinceLast: TimeInterval) -> String? {
        shown {
            $0.status = running(.acting)
            $0.status.actionFlash = .init(label: "Clicking Search", last: now.addingTimeInterval(-sinceLast))
        }.actionTitle
    }
    #expect(title(sinceLast: 0.5) == "Clicking Search")
    #expect(title(sinceLast: 0.01) == "Clicking Search")
    #expect(title(sinceLast: 2) == nil)
}

@Test func compactNotchPrioritizesCliStartupSpeakingAndActivePhases() {
    let listening = shown { $0.voice.listening = true }
    #expect(listening.phase == .listening && listening.label == "Listening")
    #expect(shown().label == "Muted")

    let retry = shown {
        $0.status = running(.thinking)
        $0.status.networkBadge = "Offline - retrying 1/3"
    }
    #expect(retry.label == "Offline - retrying 1/3")

    let speaking = shown {
        $0.voice.listening = true
        $0.voice.partialTranscript = "open youtube"
    }
    #expect(speaking.phase == .speaking && speaking.label == "Speaking" && speaking.detail == "open youtube")

    let boot = shown {
        $0.voice.listening = true
        $0.status.activity = .startingCli
        $0.status.cliStartup = "Starting agy acp…"
    }
    #expect(boot.phase == .startingCli && boot.label == "Starting agy acp…" && boot.detail == "First start")

    let acting = shown {
        $0.status = running(.acting)
        $0.status.actionFlash = .init(label: "Clicking Search", last: now)
    }
    #expect(acting.phase == .acting && acting.label == "Acting" && acting.detail == "Clicking Search")
}

@Test func compactReplyDrawerExpandsHidesAndReappearsOnNewReply() {
    let first = input { $0.status = reply("Calculator shows 100.") }
    #expect(first.replyIsVisible)
    let open = NotchPresentation(first, housing: camera, now: now)
    #expect(open.replyLines == ["Calculator shows 100."])
    #expect(NotchLayout.replyHeight(lines: open.replyLines.count) >= 34)

    var hidden = first
    hidden.dismissedReply = now
    #expect(!hidden.replyIsVisible)
    #expect(NotchPresentation(hidden, housing: camera, now: now).replyLines.isEmpty)
    #expect(NotchLayout.replyHeight(lines: 0) == 0)

    let later = now.addingTimeInterval(0.05)
    hidden.status = reply("Opened YouTube and navigated to MrBeast.", at: later)
    #expect(hidden.replyIsVisible)
    #expect(input { $0.status = reply("New replacement output.", at: later) }.replyIsVisible)
    #expect(!input { $0.status = reply("Cancelled by user.", at: later) }.replyIsVisible)
    #expect(!input { $0.status = reply(" stopped by user. ", at: later) }.replyIsVisible)
}

@Test func hangsFromTheTopCentreOfTheScreen() {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    #expect(NotchLayout.rect(CGSize(width: 166, height: 26), on: screen).origin == CGPoint(x: 673, y: 956))
    let second = CGRect(x: 1512, y: -200, width: 1920, height: 1080)
    #expect(NotchLayout.rect(CGSize(width: 200, height: 30), on: second) == CGRect(x: 2372, y: 850, width: 200, height: 30))
}

// MARK: Layout

@Test func measuresTheCameraHousing() {
    let left = CGRect(x: 0, y: 924, width: 645.5, height: 32), right = CGRect(x: 824.5, y: 924, width: 645.5, height: 32)
    #expect(NotchHousing(cameraTop: 32, left: left, right: right, menuBar: 33) == camera)
    #expect(NotchHousing(cameraTop: 32, left: nil, right: nil, menuBar: 33).width == 190)
    let plain = NotchHousing(cameraTop: 0, left: nil, right: nil, menuBar: 0)
    #expect(!plain.hasCamera && plain.height == 24, "a hidden menu bar still leaves room for the pill")
}

@Test func contentStaysClearOfTheCameraAndFitsThePanel() {
    for housing in [camera, .plain(menuBar: 24), NotchHousing(width: 230, height: 38, hasCamera: true)] {
        let panel = NotchLayout.panelSize(housing)
        for mode in NotchMode.allCases {
            let open = NotchPresentation(
                input {
                    $0.mode = mode
                    $0.status = reply(String(repeating: "word ", count: 200))
                }, housing: housing, now: now)
            let size = NotchLayout.size(open, housing)
            #expect(size.width <= panel.width && size.height <= panel.height)
            // Room beside the camera for two buttons and their gap.
            #expect((size.width - housing.width) / 2 - NotchLayout.openEar - NotchLayout.inset >= 50)
        }
        let resting = NotchLayout.size(NotchPresentation(input(), housing: housing, now: now), housing)
        #expect(resting.height == housing.height)
        #expect(resting.width == housing.width + 84)
    }
}

@Test func pointerOpensHoldsAndLeavesTheNotch() {
    let notch = CGRect(x: 600, y: 924, width: 255, height: 32)
    #expect(NotchPointer(at: CGPoint(x: 700, y: 956), notch: notch, expanded: false) == .opening, "the screen's top edge counts")
    #expect(NotchPointer(at: CGPoint(x: 700, y: 940), notch: notch, expanded: true) == .inside)
    #expect(NotchPointer(at: CGPoint(x: 700, y: 900), notch: notch, expanded: true) == .outside)
}

@Test func mascotLooksAtANearPointerOnly() {
    let mascot = CGPoint(x: 500, y: 900)
    #expect(NotchLayout.gaze(from: mascot, to: CGPoint(x: 580, y: 740)) == CGSize(width: 0.5, height: 1))
    #expect(NotchLayout.gaze(from: mascot, to: CGPoint(x: 500, y: 100)) == .zero)
}

// MARK: Text

@Test func textIsCutAndWrappedToTheWidth() {
    let font = NSFont.systemFont(ofSize: 12)
    #expect(NotchText.truncateTail("short", font: font, width: 200) == "short")
    let tail = NotchText.truncateTail("open youtube and go to mrbeast", font: font, width: 90)
    #expect(tail.hasPrefix("…") && tail.hasSuffix("mrbeast"))
    #expect(NotchText.width(tail, font) <= 90)

    let lines = NotchText.wrap("one two three\n\nfour", font: font, width: 1000, maxLines: 5)
    #expect(lines == ["one two three", "four"])
    let long = NotchText.wrap(String(repeating: "word ", count: 100), font: font, width: 200, maxLines: 5)
    #expect(long.count == 5 && long[4].hasSuffix("…") && !long[3].hasSuffix("…"))
    #expect(NotchText.wrap("a\nb\nc", font: font, width: 200, maxLines: 2) == ["a", "b…"])
    #expect(NotchText.wrap("a\nb", font: font, width: 200, maxLines: 2) == ["a", "b"])
}

@Test func replyTimeIsLocalAndTwentyFourHour() throws {
    let zone = try #require(TimeZone(secondsFromGMT: 5 * 3600 + 1800))
    #expect(NotchText.clock(Date(timeIntervalSince1970: 0), in: zone) == "05:30:00")
    let done = shown { $0.status = reply("Done.") }
    #expect(done.label == "Done" && done.detail == NotchText.clock(now))
    #expect(done.rows[2].clock == NotchText.clock(now))
}

// MARK: Presentation

@Test func detailedRowsFollowTheActivity() {
    let thinking = shown {
        $0.mode = .detailed
        $0.status = running(.thinking)
        $0.status.goal = "Draw a house"
    }
    #expect(!thinking.compact && thinking.badge == "Thinking" && thinking.transcript == "Draw a house")
    #expect(thinking.rows.map(\.title) == ["Plan", "Tools", "Reply"])
    #expect(thinking.rows.map(\.text) == ["Thinking…", "—", "—"])
    #expect(thinking.rows.map(\.isActive) == [true, false, false])

    let reading = shown {
        $0.status = running(.reading)
        $0.status.toolText = "Reading\nthe page…"
    }
    #expect(reading.rows[1].isActive && reading.rows[1].text == "Reading the page…")

    let booting = shown { $0.status = running(.startingCli) }
    #expect(booting.rows[0].text == "Starting CLI…", "one ellipsis is enough")
    #expect(shown { $0.voice.listening = true }.transcript == "Listening…")
    #expect(shown().transcript == "Muted" && shown().badge == nil)
}

@Test func namesTheCliThatStarts() {
    for (thinking, label) in [
        ("Waiting for agy", "Starting agy acp…"), ("Codex", "Starting Codex CLI…"),
        ("Claude", "Starting Claude CLI…"), ("", "Starting CLI…"),
    ] {
        let boot = shown {
            $0.status = running(.startingCli)
            $0.status.thinkingText = thinking
        }
        #expect(boot.label == label && boot.detail == "First start")
    }
    #expect(shown { $0.voice.reloading = true }.label == "Loading speech model…")
}

@Test func opensForWorkAndClosesWhenIdle() {
    #expect(!shown().expanded)
    #expect(shown { $0.hovered = true }.expanded)
    #expect(shown { $0.voice.listening = true }.expanded)
    #expect(shown { $0.status = running(.idle) }.label == "Working")
    let later = now.addingTimeInterval(15)
    #expect(shown(at: later) { $0.status = reply("Hi") }.expanded, "a compact reply stays until hidden")
    #expect(!shown(at: later) { $0.mode = .detailed; $0.status = reply("Hi") }.expanded)
    // A background CLI start never opens the full notch.
    #expect(shown { $0.mode = .detailed; $0.status.cliStartup = "Starting Codex CLI…" }.compact)
}

@Test func moodFollowsThePhase() {
    #expect(shown().mood == .idle)
    #expect(shown { $0.voice.listening = true }.mood == .listening)
    #expect(shown { $0.status = running(.verifying) }.mood == .thinking)
    #expect(shown { $0.status = running(.acting) }.mood == .acting)
    #expect(shown { $0.status = reply("Hi") }.mood == .done)
    #expect(shown { $0.status = reply("Hi"); $0.dismissedReply = now }.mood == .idle)
    let failed = shown { $0.status = reply("No"); $0.status.failed = true }
    #expect(failed.mood == .failed && failed.label == "Failed")
}

@Test func actionTitleGivesWayToThePointerAndStop() {
    var acting = NotchInput()
    acting.status = running(.acting)
    acting.status.actionFlash = .init(label: "Typing", last: now)
    func title(_ input: NotchInput) -> String? { NotchPresentation(input, housing: camera, now: now).actionTitle }
    #expect(title(acting) == "Typing")
    var hovered = acting
    hovered.hovered = true
    #expect(title(hovered) == nil)
    acting.status.cancelled = true
    #expect(title(acting) == nil)
}

// MARK: Model

@MainActor @Test func clicksReachTheRightCallback() {
    let time = Box(now)
    let model = NotchModel(clock: { time.value })
    var calls: [String] = []
    model.onToggleMicrophone = { calls.append("mic") }
    model.onModeChange = { calls.append($0.rawValue) }
    model.onStop = { calls.append("stop") }
    model.onHideReply = { calls.append("hide") }

    model.activate()
    #expect(model.shown.expanded, "the click is acknowledged before the microphone is on")
    model.status = running(.thinking)
    model.activate()
    #expect(model.mode == .detailed)
    model.toggleMode()
    model.status = reply("Finished.")
    model.hideReply()
    #expect(calls == ["mic", "detailed", "compact", "hide"])
    #expect(model.shown.replyLines.isEmpty)
}

@MainActor @Test func stopDismissesTheReplyAndSaysSo() {
    let time = Box(now)
    let model = NotchModel(clock: { time.value })
    var stops = 0
    model.onStop = { stops += 1 }
    model.status = reply("Earlier answer")
    model.stop()
    #expect(stops == 1 && model.shown.label == "Stopped" && model.shown.stopIsFlashing)
    #expect(model.shown.replyLines.isEmpty)
    time.with { $0 = now.addingTimeInterval(1) }
    model.refresh()
    #expect(!model.shown.expanded)
}

@MainActor @Test func publishesOnlyVisibleChanges() {
    let model = NotchModel(clock: { now })
    var count = 0
    let watch = model.objectWillChange.sink { count += 1 }
    var voice = VoiceUiState()
    voice.micName = "Built-in"
    model.voice = voice
    #expect(count == 0)
    voice.listening = true
    voice.waveform[3] = 0.1
    model.voice = voice
    #expect(count == 1 && model.meter.levels[3] == 0.1)
    voice.waveform[3] = 0.15
    model.voice = voice
    #expect(count == 1, "the level alone redraws only the meter")
    withExtendedLifetime(watch) {}
}

@Test func sleepsUntilTheNextChange() {
    var state = input { $0.mode = .detailed; $0.status = reply("Hi") }
    #expect(state.nextChange(after: now) == now.addingTimeInterval(14))
    state.stopFeedbackUntil = now.addingTimeInterval(1)
    #expect(state.nextChange(after: now) == now.addingTimeInterval(1))
    #expect(input().nextChange(after: now) == nil, "nothing runs while idle")
}
