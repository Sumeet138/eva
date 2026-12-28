import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation
import Testing
@testable import EvaAgent

let streamBreak = "<break>"

/// An OpenAI-style model on 127.0.0.1. `answer` gets the number of the request, from 1, and returns the decision
/// JSON, or `nil` to leave the request without an answer. An answer with `streamBreak` in it is streamed in two parts,
/// 300 ms apart.
final class FakeModel: @unchecked Sendable {
    let base: String
    private let isStopped = AtomicFlag()
    private let received = Shared<[String]>([])
    private let open = Shared<[Int32]>([])

    var requests: [String] { received.with { $0 } }

    init(_ answer: @escaping @Sendable (Int) -> String?) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                bind(listener, a, size) == 0 && listen(listener, 8) == 0 && getsockname(listener, a, &size) == 0
            }
        }
        guard bound else { throw EvaError("could not start the fake model") }
        base = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
        Thread.detachNewThread { [received, open, isStopped] in
            // Only this thread closes the socket. Its number is reused at once, so closing it elsewhere would let
            // this loop accept the requests of another test's model.
            defer { close(listener) }
            while !isStopped.load() {
                var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                if poll(&waiting, 1, 20) <= 0 { continue }
                let sock = accept(listener, nil, nil)
                if sock < 0 { return }
                var on: Int32 = 1
                setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                let request = Self.read(sock)
                let count = received.with { $0.append(request); return $0.count }
                guard let content = answer(count) else {
                    open.with { $0.append(sock) }
                    continue
                }
                if let (first, rest) = content.splitOnce(streamBreak) {
                    func send(_ text: String) { _ = write(sock, Array(text.utf8), text.utf8.count) }
                    func event(_ delta: some StringProtocol) -> String {
                        "data: \((["choices": [["delta": ["content": .string(String(delta))]]]] as JSONValue).jsonString)\n\n"
                    }
                    send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" + event(first))
                    Thread.sleep(forTimeInterval: 0.3)
                    send(event(rest) + "data: [DONE]\n\n")
                    close(sock)
                    continue
                }
                let body = (["choices": [["message": ["content": .string(content)]]]] as JSONValue).jsonString
                let reply = Array("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
                _ = write(sock, reply, reply.count)
                close(sock)
            }
        }
    }

    func stop() {
        isStopped.store(true)
        open.with {
            $0.forEach { close($0) }
            $0 = []
        }
    }

    private static func read(_ sock: Int32) -> String {
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(sock, &chunk, chunk.count)
            if n <= 0 { break }
            bytes += chunk[..<n]
            guard let (head, body) = String(decoding: bytes, as: UTF8.self).splitOnce("\r\n\r\n") else { continue }
            let length = head.asciiLowercased().textLines().compactMap { line in
                String(line).strippingPrefix("content-length:").flatMap { Int($0.trimmed()) }
            }.first ?? 0
            if body.utf8.count >= length { break }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

extension ScreenReader {
    /// Tools see `snapshot` instead of the real screen. `windows` go front to back.
    static func showing(_ snapshot: UiSnapshot, windows: [WindowInfo]? = nil) -> ScreenReader {
        let windows = windows ?? [snapshot.window]
        return ScreenReader(
            snapshot: { _ in snapshot }, listWindows: { windows }, listTabs: { _ in snapshot.browserTabs },
            front: { snapshot.window }, shownWindows: { windows.map { ShownWindow($0) } }, lumaFrame: { _, _ in nil })
    }
}

/// A harness that cannot reach the desktop, the network or the user's files.
struct Rig {
    let hub = SteeringHub()
    let traces = TraceStore(logDirectory: nil)
    let fake = FakeInput()
    let model: FakeModel
    var harness: AgentHarness
    var cfg = AppConfig()

    static let snapshot = UiSnapshot(
        window: WindowInfo(hwnd: 7, title: "Checklist", processName: "Notes"),
        nodes: (0..<12).map { UiNode(id: "e\($0)", role: "btn", name: "Item \($0)", isEnabled: true) })

    /// `onHotkey` runs inside every key press, with the number of the press.
    init(
        onHotkey: @escaping @Sendable (SteeringHub, Int) -> Void = { _, _ in },
        _ answer: @escaping @Sendable (Int) -> String?
    ) throws {
        model = try FakeModel(answer)
        let root = FileManager.default.temporaryDirectory.appending(path: "eva-harness-\(UUID().hyphenated)")
        var executor = ToolExecutor(uia: .start(), cursor: nil, apps: AppCatalog(), memory: MemoryStore(root: root))
        var input = fake.guarded
        let press = input.raw.hotkey, presses = Shared(0)
        input.raw.hotkey = { [hub] keys in
            try press(keys)
            onHotkey(hub, presses.with { $0 += 1; return $0 })
        }
        executor.input = input
        executor.reader = .showing(Self.snapshot)

        cfg.provider = .openAiByok
        cfg.model = "test-model"
        cfg.byok.openaiBaseUrl = model.base
        cfg.byok.openaiApiKey = "test"
        cfg.animateCursor = false
        cfg.networkHealthMonitoring = false

        harness = AgentHarness(providers: ProviderEngine(), executor: executor, traces: traces, hub: hub)
        harness.desktop = HarnessDesktop(
            foreground: { 7 }, snapshotForeground: { _ in Self.snapshot }, snapshotWindow: { _, _ in Self.snapshot },
            listWindows: { [Self.snapshot.window] }, queryControls: { _, _, _, _ in [] }, readTextRows: { _ in [] },
            screenshot: { _, _, _ in throw EvaError("no screen in tests") },
            rawFrame: { throw EvaError("no screen in tests") }, appNotes: { AppNotesStore() },
            shownWindows: { [ShownWindow(Self.snapshot.window)] })
        harness.providers.forAccount(cfg.accountId(cfg.provider)).markReady(
            cfg.provider, byok: cfg.api(), model: cfg.model, effort: cfg.reasoningEffort, latencyMs: 15)
    }

    /// Puts `snapshot` on the pretended screen, for the harness and for the tools.
    mutating func show(_ snapshot: UiSnapshot) {
        harness.desktop.foreground = { snapshot.window.hwnd }
        harness.desktop.snapshotForeground = { _ in snapshot }
        harness.desktop.snapshotWindow = { _, _ in snapshot }
        harness.desktop.listWindows = { [snapshot.window] }
        harness.desktop.shownWindows = { [ShownWindow(snapshot.window)] }
        harness.executor.reader = .showing(snapshot)
    }

    /// `changes` on screen are already waiting when the run starts.
    func run(_ goal: String, changes: [String] = []) async throws -> AgentRunOutcome {
        defer { model.stop() }
        let events = hub.subscribe()
        for change in changes { hub.send(.domChange(change)) }
        let input = SteerEvent.voiceFinal(goal, words: goal.splitWhitespace().count).inSession(91).inUtterance(1)
        return try await harness.runWithEvents(input, cfg, events)
    }

    var hotkeys: Int { fake.sent.filter { $0.startsWith("hotkey") }.count }

    func events(_ out: AgentRunOutcome) -> [TraceEvent] { traces.getRun(out.runId)?.events ?? [] }
}

/// A plan that presses Escape `count` times. The last step does not look at the screen.
private func plan(_ count: Int) -> String {
    let press: JSONValue = ["tool": "hotkey", "args": ["keys": "escape"]]
    let last: JSONValue = ["tool": "list_apps", "args": [:]]
    return (["thought": "Working through the checklist", "steps": .array(Array(repeating: press, count: count) + [last])]
        as JSONValue).jsonString
}

private func followUp(_ text: String) -> SteerEvent {
    .voiceFinal(text, words: text.splitWhitespace().count).inSession(91).inUtterance(2)
}

@Suite(.timeLimit(.minutes(1))) struct HarnessRunTests {
    private let goal = "Work through the checklist carefully"

    @Test func aRunCompletes() async throws {
        let rig = try Rig { $0 == 1 ? plan(2) : #"{"done":"Finished"}"# }
        let out = try await rig.run(goal)
        #expect(out.success, "\(out.summary)")
        #expect(out.summary == "Finished")
        #expect(rig.hotkeys == 2)
        #expect(rig.model.requests.count == 2)
        #expect(rig.model.requests.last?.contains("LAST RESULT") == true)
        #expect(out.history == [SessionTurn(goal: goal, summary: "Finished")])
        let status = rig.harness.status()
        #expect(!status.running && status.activity == .idle && status.outputText == "Finished")
        #expect(rig.traces.getRun(out.runId)?.metrics.modelCalls == 2)
    }

    @Test func anUnreadableReplyIsRetriedOnce() async throws {
        let rig = try Rig { _ in "no plan here" }
        let out = try await rig.run(goal)
        #expect(!out.success)
        #expect(out.summary.contains("returned two unreadable plans. Try again or switch models."))
        #expect(rig.model.requests.count == 2)
        #expect(rig.model.requests.last?.contains("Your last response was not valid JSON.") == true)
    }

    @Test func threeTurnsWithoutProgressStopTheRun() async throws {
        let rig = try Rig { _ in #"{"steps":[]}"# }
        let out = try await rig.run(goal)
        #expect(!out.success)
        #expect(out.summary.startsWith("Stopped after three turns without progress."), "\(out.summary)")
        #expect(rig.model.requests.count == 3)
    }

    @Test func stopInterruptsAPendingModelTurn() async throws {
        let rig = try Rig { _ in nil }
        let stopped = Shared<ContinuousClock.Instant?>(nil)
        let stopper = Task { [hub = rig.hub, model = rig.model] in
            while model.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            stopped.with { $0 = .now }
            hub.requestCancel()
        }
        defer { stopper.cancel() }
        let out = try await rig.run(goal)
        let asked = try #require(stopped.with { $0 })
        #expect(ContinuousClock.now - asked < .seconds(2))
        #expect(!out.success)
        #expect(out.summary == "Cancelled by user.")
        #expect(rig.fake.sent.isEmpty)
        #expect(!rig.harness.status().running)
    }

    @Test func cancellingTheCallingTaskStopsAPendingModelTurn() async throws {
        let rig = try Rig { _ in nil }
        let run = Task { try await rig.run(goal) }
        while rig.model.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let asked = ContinuousClock.now
        run.cancel()
        let out = try await run.value
        #expect(ContinuousClock.now - asked < .seconds(2))
        #expect(out.summary == "Cancelled by user.")
    }

    @Test func stopPreventsTheNextTool() async throws {
        let rig = try Rig(onHotkey: { hub, _ in hub.requestCancel() }) { _ in plan(5) }
        let out = try await rig.run(goal)
        #expect(!out.success)
        #expect(out.summary == "Cancelled by user.")
        #expect(rig.model.requests.count == 1)
        // Nothing may start later either.
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.hotkeys == 1)
        #expect(rig.events(out).filter { $0.kind == .toolCall }.count == 1)
    }

    @Test func stopEndsARunWhileAToolBlocks() async throws {
        let release = DispatchSemaphore(value: 0)
        let rig = try Rig(onHotkey: { hub, _ in
            hub.requestCancel()
            release.wait()
        }) { _ in plan(5) }
        let asked = ContinuousClock.now
        let out = try await rig.run(goal)
        #expect(ContinuousClock.now - asked < .seconds(5))
        #expect(out.summary == "Cancelled by user.")
        release.signal()
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.hotkeys == 1)
    }

    @Test func anAddedClauseMergesIntoTheRunningTaskAndKeepsItsSteps() async throws {
        let rig = try Rig(onHotkey: { hub, n in
            if n == 1 { hub.send(followUp("and use blue for the boxes")) }
        }) { $0 == 1 ? plan(8) : #"{"done":"Finished"}"# }
        let out = try await rig.run(goal)
        #expect(out.success, "\(out.summary)")
        #expect(rig.hotkeys == 8)
        #expect(out.latestInput.text.contains("checklist") && out.latestInput.text.contains("use blue for the boxes"))
        #expect(rig.model.requests.last?.contains("use blue for the boxes") == true)
        #expect(rig.events(out).contains { $0.title.startsWith("Final Utterance Steer") })
    }

    @Test func aChangeStopsTheQueuedSteps() async throws {
        let rig = try Rig(onHotkey: { hub, n in
            if n == 1 { hub.send(followUp("use blue for the boxes")) }
        }) { $0 == 1 ? plan(8) : #"{"done":"Finished"}"# }
        let out = try await rig.run(goal)
        #expect(out.success, "\(out.summary)")
        #expect(rig.hotkeys < 8)
        let second = try #require(rig.model.requests.dropFirst().first)
        #expect(second.contains("use blue for the boxes") && second.contains("planned steps were not run"))
    }

    @Test func anInterruptionPausesTheTaskAndResumesIt() async throws {
        let rig = try Rig(onHotkey: { hub, n in
            if n == 1 { hub.send(followUp("wait, first check the second item")) }
        }) { n in
            switch n {
            case 1: plan(8)
            case 2: #"{"done":"Checked the second item"}"#
            default: #"{"done":"Finished"}"#
            }
        }
        let out = try await rig.run(goal)
        #expect(out.success, "\(out.summary)")
        #expect(out.summary == "Finished")
        #expect(out.latestInput.text == goal)
        #expect(out.pendingTasks.isEmpty)
        #expect(out.history.map(\.summary) == ["Checked the second item", "Finished"])
        #expect(rig.hotkeys < 8)
        let titles = rig.events(out).map(\.title)
        for title in ["Paused task", "New active task", "Interruption completed", "Resuming task"] {
            #expect(titles.contains(title), "\(title)")
        }
        #expect(rig.model.requests.count == 3)
        #expect(rig.model.requests.last?.contains("[RESUMED TASK]") == true)
    }

    @Test func aStreamedActionRunsEarlyAndOnlyOnce() async throws {
        let first = #"{"thought":"Finding apps","steps":[{"tool":"list_apps","args":{}},"#
        let rest = #"{"tool":"hotkey","args":{"keys":"escape"}},{"tool":"memory_search","args":{"query":"checklist"}}]}"#
        let rig = try Rig { $0 == 1 ? first + streamBreak + rest : #"{"done":"Finished"}"# }
        let out = try await rig.run(goal)
        #expect(out.success, "\(out.summary)")
        let events = rig.events(out)
        #expect(events.filter { $0.kind == .streamAction }.map(\.title) == ["Streamed #1 · list_apps"])
        #expect(!events.contains { $0.title == "Tool: list_apps" })
        #expect(rig.hotkeys == 1)
        #expect(rig.model.requests.last?.contains("- list_apps: ") == true)
    }

    @Test func aDeniedConfirmationBlocksTheAction() async throws {
        var rig = try Rig { _ in #"{"tool":"click","args":{"id":"e1","name":"Delete account"}}"# }
        let asked = Shared<[String]>([])
        rig.cfg.confirmDialogEnabled = true
        rig.harness = rig.harness.withConfirmHandler { action, target, _ in
            asked.with { $0.append("\(action)|\(target)") }
            return false
        }
        let out = try await rig.run(goal)
        #expect(!out.success)
        #expect(out.summary == "Blocked consequential action 'click' — denied in Confirm dialog.")
        #expect(asked.with { $0 } == ["Clicking Delete account|Checklist"])
        #expect(rig.fake.sent.isEmpty)
    }

    @Test func aSecondRunIsRefusedWhileOneIsActive() async throws {
        let rig = try Rig { _ in nil }
        let first = Task { try await rig.run(goal) }
        while rig.model.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await #expect(throws: EvaError("Another task is already active")) {
            try await rig.harness.runTask("Check the first item", rig.cfg)
        }
        #expect(rig.harness.status().running)
        rig.hub.requestCancel()
        _ = try await first.value
    }
}
