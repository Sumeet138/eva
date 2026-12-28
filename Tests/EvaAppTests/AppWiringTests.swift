import Carbon.HIToolbox
@testable import EvaAgent
import EvaCore
import EvaVoice
import Foundation
import Testing
@testable import EvaApp

// MARK: Shortcut

@Test func validatesShortcuts() throws {
    for valid in ["Alt+Shift+Space", "Cmd+Shift+K", " Ctrl + alt + k ", "Shift+F9"] {
        #expect(throws: Never.self, "\(valid)") { try Hotkey.parse(valid) }
    }
    for invalid in ["", "Alt", "A", "Alt+Shift+X+Y", "Ctrl+Ctrl+K", "Alt+Unknown"] {
        #expect(throws: EvaError.self, "\(invalid)") { try Hotkey.parse(invalid) }
    }
    for invalid in ["Alt+", "+K", "K+Alt+J", "Alt+Shift"] {
        #expect(throws: EvaError.self, "\(invalid)") { try Hotkey.parse(invalid) }
    }
    #expect(try Hotkey.parse(HotkeyConfig().toggleNotch)
        == Hotkey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey)))
    #expect(try Hotkey.parse("Option+Command+F9") == Hotkey(keyCode: UInt32(kVK_F9), modifiers: UInt32(optionKey | cmdKey)))
}

// MARK: Stop

/// `#expect` cannot call mutating functions.
private final class Esc {
    var stop = EscStop()
    func poll(running: Bool, escDown: Bool, synthetic: Bool) -> Bool {
        stop.poll(running: running, escDown: escDown, synthetic: synthetic)
    }
}

@Test func escStopsOncePerPressWhileATaskRuns() {
    let esc = Esc()
    #expect(!esc.poll(running: false, escDown: true, synthetic: false), "nothing to stop")
    #expect(esc.poll(running: true, escDown: true, synthetic: false), "still held when the task starts")
    #expect(!esc.poll(running: true, escDown: true, synthetic: false), "held, not pressed again")
    #expect(!esc.poll(running: true, escDown: false, synthetic: false))
    #expect(esc.poll(running: true, escDown: true, synthetic: false), "a second press")
}

@Test func escPressedByEvaDoesNotStop() {
    let esc = Esc()
    #expect(!esc.poll(running: true, escDown: true, synthetic: true))
    #expect(!esc.poll(running: true, escDown: false, synthetic: true))
    #expect(!esc.poll(running: true, escDown: true, synthetic: true))
    #expect(esc.poll(running: true, escDown: true, synthetic: false), "the user is holding it too")
}

private func sequence(running: Bool, _ log: Box<[String]>) -> StopSequence {
    @Sendable func add(_ step: String) { log.with { $0.append(step) } }
    return StopSequence(StopSequence.Steps(
        isRunning: { running }, releaseInputs: { add("release") }, cancel: { add("cancel") },
        stopListening: { add("mute") }, clearLens: { add("lens") }, setStatus: { add($0) }))
}

@Test func stopReleasesInputsFirst() {
    let log = Box<[String]>([])
    let stop = sequence(running: true, log)
    #expect(stop.lastStop == nil)
    stop.perform()
    #expect(log.value == ["release", "cancel", "mute", "lens", "Stopping…"] && stop.lastStop != nil)
    let idle = Box<[String]>([])
    sequence(running: false, idle).perform()
    #expect(idle.value == ["release", "cancel", "mute", "lens"])
}

@Test func aStopThatANewRunClearedStillClosesTheCard() {
    let hub = SteeringHub()
    hub.requestCancel()
    hub.resetForRun()
    let card = ConfirmState(ConfirmRequest(action: "a", target: "", detail: ""), voice: nil, hub: hub)
    card.tick(escDown: false)
    #expect(card.outcome == nil, "an earlier stop is not about this card")
    hub.requestCancel()
    hub.resetForRun()
    card.tick(escDown: false)
    #expect(card.outcome == .denied)
}

// MARK: Steering

/// Runs that end when told to, and what they were given.
private final class Runs: @unchecked Sendable {
    let log = Box<[String]>([])
    let running = Box(false)
    let stopped = Box<Date?>(nil)

    func loop(_ run: @escaping @Sendable (SteerEvent) throws -> String) -> SteeringLoop<String> {
        SteeringLoop(
            isRunning: { [running] in running.value }, prepare: { [log] in log.with { $0.append("prepare") } },
            lastStop: { [stopped] in stopped.value }, willRun: {},
            run: { [log] event, previous, _ in
                log.with { $0.append("\(event.text) after \(previous ?? "nothing")") }
                return try run(event)
            },
            didRun: { [log] result in if case .failure = result { log.with { $0.append("failed") } } })
    }

    func wait(for count: Int) async {
        for _ in 0..<400 where log.value.count < count { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

@Test func eachIntentContinuesTheSession() async {
    let hub = SteeringHub(), runs = Runs()
    let events = hub.subscribe()
    hub.send(.domChange("window changed"))
    hub.send(.textFinal("one", words: 1))
    hub.send(.textFinal("two", words: 1))
    hub.requestCancel() // only wakes the runner
    hub.send(.voicePartial("three", delta: "three", words: 1))
    hub.send(.textFinal("four", words: 1))
    let loop = runs.loop { event in
        if event.text == "three" { throw EvaError("busy") }
        return "<\(event.text)>"
    }
    let task = Task { await loop.listen(to: events) }
    await runs.wait(for: 5)
    task.cancel()
    await task.value
    #expect(runs.log.value == ["one after nothing", "two after <one>", "three after <two>", "failed", "four after <two>"])
}

@Test func wordsFromBeforeAStopStartNothing() async {
    let hub = SteeringHub(), runs = Runs()
    let events = hub.subscribe()
    hub.send(.textFinal("old", words: 1))
    runs.stopped.with { $0 = Date() }
    var later = SteerEvent.textFinal("new", words: 1)
    later.timestamp = Date().addingTimeInterval(1)
    hub.send(later)
    let task = Task { await runs.loop { $0.text }.listen(to: events) }
    await runs.wait(for: 1)
    task.cancel()
    #expect(runs.log.value == ["new after nothing"])
}

@Test func preparesOnlyWhileIdle() async {
    let hub = SteeringHub(), runs = Runs()
    let events = hub.subscribe()
    let task = Task { await runs.loop { $0.text }.listen(to: events) }
    hub.send(.prepareSession(""))
    await runs.wait(for: 1)
    #expect(runs.log.value == ["prepare"])
    runs.running.with { $0 = true }
    hub.send(.prepareSession(""))
    try? await Task.sleep(for: .milliseconds(50))
    #expect(runs.log.value == ["prepare"])
    task.cancel()
}

@Test func typedLines() {
    #expect(TypedCommand("  ") == .nothing)
    #expect(TypedCommand("Stop") == .stop && TypedCommand("cancel") == .stop)
    #expect(TypedCommand(" open  Notes and type Hi! ") == .send(text: "open Notes and type Hi!", words: 5))
    #expect(TypedCommand("stop the music in Spotify") == .send(text: "stop the music in Spotify", words: 5))
}

// MARK: Status

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func status(
    cancelled: Bool = false, failed: Bool = false, cli: String? = nil, notice: AppNotice? = nil,
    _ change: (inout LiveStatus) -> Void = { _ in }
) -> NotchStatus {
    var live = LiveStatus()
    change(&live)
    return NotchStatus(live, cancelled: cancelled, failed: failed, cliStartup: cli, notice: notice)
}

@Test func theNotchShowsTheAgentsStatus() {
    #expect(status() == NotchStatus())
    let shown = status(cli: "Starting Codex CLI…") {
        $0.running = true
        $0.activity = .acting
        $0.goal = "goal"
        $0.thinkingText = "plan"
        $0.toolText = "tool"
        $0.outputText = "reply"
        $0.outputUpdatedAt = now
        $0.actionFlash = .init(began: now, last: now.addingTimeInterval(1), label: "Clicking")
        $0.offlineRetry = "Offline - retrying 1/3"
        $0.networkBadge = "Weak"
    }
    var expected = NotchStatus()
    expected.running = true
    expected.activity = .acting
    expected.goal = "goal"
    expected.thinkingText = "plan"
    expected.toolText = "tool"
    expected.outputText = "reply"
    expected.outputUpdatedAt = now
    expected.actionFlash = .init(label: "Clicking", last: now.addingTimeInterval(1))
    expected.offlineRetry = "Offline - retrying 1/3"
    expected.networkBadge = "Weak"
    expected.cliStartup = "Starting Codex CLI…"
    #expect(shown == expected)

    let pairs: [(Activity, NotchActivity)] = [
        (.idle, .idle), (.startingCli, .startingCli), (.reading, .reading), (.thinking, .thinking), (.acting, .acting),
        (.watching, .watching), (.verifying, .verifying),
    ]
    for (from, to) in pairs { #expect(NotchActivity(from) == to) }
}

@Test func failuresAreRedOnceTheTaskEnded() {
    #expect(status(failed: true).failed)
    #expect(!status(failed: true) { $0.running = true }.failed)
    #expect(!status(cancelled: true, failed: true).failed, "a stop is not a failure")
}

@Test func aNoticeGivesWayToANewerReplyAndToARun() {
    let notice = AppNotice(text: "Voice is off.", date: now)
    let shown = status(notice: notice)
    #expect(shown.outputText == "Voice is off." && shown.outputUpdatedAt == now && shown.failed)
    #expect(status(notice: notice) { $0.running = true }.outputText == "")
    let older = status(notice: notice) { $0.outputText = "Done"; $0.outputUpdatedAt = now.addingTimeInterval(-5) }
    #expect(older.outputText == "Voice is off.")
    let newer = status(notice: notice) { $0.outputText = "Done"; $0.outputUpdatedAt = now.addingTimeInterval(5) }
    #expect(newer.outputText == "Done" && !newer.failed)
}

@Test func saysStoppingUntilTheTaskHasEnded() {
    func label(_ status: NotchStatus) -> String {
        var input = NotchInput()
        input.status = status
        return NotchPresentation(input, housing: .plain(menuBar: 24), now: now).label
    }
    #expect(label(status(cancelled: true) { $0.running = true; $0.activity = .thinking }) == "Stopping…")
    #expect(label(status(cancelled: true)) == "Muted")
}

@MainActor @Test func looksOftenOnlyWhileSomethingMoves() {
    func interval(_ running: Bool, _ listening: Bool, _ starting: Bool, _ sinceWake: TimeInterval) -> TimeInterval {
        StatusFeed.interval(running: running, listening: listening, starting: starting, sinceWake: sinceWake)
    }
    #expect(interval(false, false, false, 60) == StatusFeed.idle)
    #expect(interval(true, false, false, 60) == StatusFeed.active)
    #expect(interval(false, true, false, 60) == StatusFeed.active)
    #expect(interval(false, false, true, 60) == StatusFeed.active)
    #expect(interval(false, false, false, 0.5) == StatusFeed.active)
}

@MainActor @Test func theFeedFillsTheModel() {
    let model = NotchModel(clock: { now })
    var live = LiveStatus(), voice = VoiceUiState()
    let feed = StatusFeed(model) { (live, voice, false, nil) }
    defer { feed.stop() }
    live.goal = "goal"
    live.running = true
    voice.listening = true
    var looks = 0
    feed.onLook = { _ in looks += 1 }
    feed.wake()
    #expect(model.status.goal == "goal" && model.voice.listening && looks == 1)
}

// MARK: Voice, menu and permissions

@Test func turningTheMicrophoneOn() {
    let ready = VoiceSetupStatus(microphone: .granted, speech: .granted, onDevice: true)
    func next(
        listening: Bool = false, enabled: Bool = true, engine: Bool = true, _ setup: VoiceSetupStatus, canAsk: Bool = true
    ) -> MicrophoneStep {
        .next(listening: listening, enabled: enabled, engineReady: engine, setup: setup, canAsk: canAsk)
    }
    #expect(next(ready) == .start)
    #expect(next(engine: false, ready) == .loadAndStart)
    var denied = ready
    denied.microphone = .denied
    #expect(next(listening: true, denied) == .stop, "off always works")
    guard case .explain(let why) = next(denied) else { return #expect(Bool(false)) }
    #expect(why.contains("Microphone") && voiceOffMessage(why).contains("Typed commands still work"))
    var unasked = ready
    unasked.speech = .notDetermined
    #expect(next(unasked) == .askPermission)
    #expect(next(unasked, canAsk: false) == .explain(MicrophoneStep.bareBinary))
    guard case .explain = next(enabled: false, unasked) else { return #expect(Bool(false)) }
}

@Test func menuNotesStayShort() {
    #expect(MenuState.shortened("two\nlines") == "two lines")
    #expect(MenuState.shortened(String(repeating: "x", count: 200)).count == 70)
}

@Test func permissionPanes() {
    #expect(PermissionPane.accessibility.url.absoluteString
        == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    #expect(PermissionPane.screenRecording.url.absoluteString.hasSuffix("?Privacy_ScreenCapture"))
    #expect(DesktopPermissions(accessibility: true, screenRecording: true).complete)
    #expect(!DesktopPermissions(accessibility: true, screenRecording: false).complete)
}
