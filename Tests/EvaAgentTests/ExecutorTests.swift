import EvaAccessibility
import EvaCore
import EvaDesktop
import Foundation
import Testing
@testable import EvaAgent

private func makeNode(_ id: String, _ role: String, _ name: String, enabled: Bool = true) -> UiNode {
    UiNode(id: id, role: role, name: name, isEnabled: enabled)
}

private func snapshot(_ title: String, _ process: String, _ width: Int = 2000, _ height: Int = 1000) -> UiSnapshot {
    UiSnapshot(window: WindowInfo(
        hwnd: 1, title: title, processName: process, rect: Rect(left: 0, top: 0, right: width, bottom: height),
        isForeground: true))
}

@Suite struct ExecutorTests {
    private static let memory = MemoryStore(
        root: FileManager.default.temporaryDirectory.appending(path: "eva-agent-tests", directoryHint: .isDirectory))

    /// Sends no real input and keeps its memory in a temporary folder.
    private func executor(_ fake: FakeInput = FakeInput()) -> ToolExecutor {
        var out = ToolExecutor(uia: .start(), cursor: nil, apps: AppCatalog(), memory: Self.memory)
        out.input = fake.guarded
        out.reader = .showing(desktop())
        return out
    }

    private func run(
        _ fake: FakeInput, _ tool: String, _ args: JSONValue, _ snap: UiSnapshot?, hub: SteeringHub? = nil
    ) async throws -> ExecutedAction {
        try await executor(fake).executeObserved(
            tool, args, lastSnap: snap, cfg: AppConfig(), observeAfter: false, cancelHub: hub)
    }

    // MARK: Core behaviour

    @Test func inspectReportsMissingAccessibilityPermission() async {
        if AX.trusted() { return }
        do {
            _ = try await run(FakeInput(), "inspect", [:], nil)
            Issue.record("inspect must fail without access")
        } catch {
            #expect("\(error)".containsText("Accessibility permission is off"))
        }
    }

    @Test func keepsAnOversizedSketchInsideBlankPaper() throws {
        var args: JSONValue = ["strokes": [[[100, 100], [1500, 500]]], "smooth": false]
        fitPaper(&args, Rect(left: 800, top: 600, right: 1800, bottom: 1200))
        let points = try parseDrawStrokesArgs(args)
        #expect(points[0].allSatisfy { $0.x > 800 && $0.x < 1800 && $0.y > 600 && $0.y < 1200 })
        #expect(points[0][0].x + points[0][1].x == 2600)
    }

    @Test func actionCaptionsDoNotEchoTypedTextClipboardOrUrlSecrets() {
        let args: JSONValue = [
            "url": "https://user:secret@www.example.com/private?token=key", "text": "secret", "paste": true,
            "direction": "down",
        ]
        #expect(actionCaption("open_url", args) == "Opening example.com")
        #expect(actionCaption("type_text", args) == "Typing")
        #expect(actionCaption("clipboard_write", args) == "Pasting")
        #expect(actionCaption("scroll", args) == "Scrolling down")
    }

    @Test func blenderAndCanvasAppsComputeViewportHoverCenter() {
        #expect(viewportHoverPoint(snapshot("Blender 4.2", "blender.exe")) == PixelPoint(840, 460))
        #expect(viewportHoverPoint(snapshot("Main: Excalidraw Whiteboard", "Dia.exe")) == PixelPoint(1000, 500))
        #expect(viewportHoverPoint(snapshot("Untitled - Notepad", "Notepad.exe")) == nil)
    }

    @Test func parsesBlenderMiddleAndModifierViewportDrags() throws {
        let snap = snapshot("Blender 5.3", "blender.exe")
        // Omitting from_x/from_y in Blender with dx/dy auto-targets 3D viewport center + MMB relative orbit!
        let orbit = try parseDragRequest(["dx": 240, "dy": -60], snap)
        #expect(orbit.from == PixelPoint(840, 460))
        #expect(orbit.to == PixelPoint(1080, 400))
        #expect(orbit.button == .middle)
        #expect(orbit.relative)
        #expect(orbit.holdMs == 36)

        // Shift + Middle pan
        let pan = try parseDragRequest(["button": "middle", "modifiers": "shift", "dx": -150, "dy": 80], snap)
        #expect(pan.button == .middle)
        #expect(pan.modifiers == "shift")
        #expect(pan.relative)

        // Explicit Left drag on Blender's XYZ Navigation Gizmo keeps exact coords with 36ms hold!
        let gizmo = try parseDragRequest(["from_x": 1480, "from_y": 170, "to_x": 1360, "to_y": 210], snap)
        #expect(gizmo.button == .left)
        #expect(!gizmo.relative)
        #expect(gizmo.holdMs == 36)
        #expect(gizmo.stepMs == 8)
    }

    @Test func guardsAgainstTargetingOwnEvaWindowOrApp() {
        #expect(isSelfTargetQuery("Eva"))
        #expect(isSelfTargetQuery("eva.exe"))
        #expect(isSelfTargetQuery("eva"))
        #expect(!isSelfTargetQuery("Dia"))
        #expect(!isSelfTargetQuery("WhatsApp"))

        // Smart open_url reuse detects root app URLs vs search/creation/deep URLs
        #expect(reusableTabQueryForUrl("https://web.whatsapp.com/", [:]) == "whatsapp")
        #expect(reusableTabQueryForUrl("https://excalidraw.com/", [:]) == "excalidraw")
        #expect(reusableTabQueryForUrl("https://web.whatsapp.com/", ["new_tab": true]) == nil)
        #expect(reusableTabQueryForUrl("https://www.youtube.com/results?search_query=lofi", [:]) == nil)
        #expect(reusableTabQueryForUrl("https://docs.new", [:]) == nil)
    }

    @Test func recognizesChromiumAndElectronScrollHosts() {
        #expect(isChromiumOrBrowser("Dia.exe"))
        #expect(isChromiumOrBrowser("chrome.exe"))
        #expect(isChromiumOrBrowser("T3 Code.exe"))
        #expect(!isChromiumOrBrowser("explorer.exe"))
    }

    @Test func parsesDrawStrokesShapesAndUiaHighlightAnnotations() throws {
        let strokes = try parseDrawStrokesArgs([
            "shapes": [
                ["type": "circle", "cx": 500, "cy": 500, "rx": 60],
                ["type": "star", "cx": 700, "cy": 400, "r_outer": 40, "tips": 5],
            ],
            "strokes": [[[100, 100], [140, 80], [180, 100]]],
        ])
        #expect(strokes.count == 3)

        let snap = UiSnapshot(nodes: [UiNode(
            id: "e18", role: "item", name: "setup.exe", rect: Rect(left: 400, top: 320, right: 640, bottom: 348),
            actions: [.invoke], isEnabled: true)])
        let items = try parseAnnotationArgs(
            ["id": "e18", "color": "green", "label": "setup.exe is here", "arrow": true], snap)
        #expect(items.count == 2) // Box + pointer Arrow!

        guard case .region(left: 384, top: 304, _, _) = try #require(parseRegionScope(["name": "setup.exe"], snap)) else {
            Issue.record("wrong region")
            return
        }
    }

    @Test func evaluatesParsedDomWatchPredicatesForAppearGoneChangeAndChatReply() throws {
        func spec(_ args: JSONValue, _ snap: UiSnapshot?) throws -> DomWatchSpec { try #require(parseDomWatchSpec(args, snap)) }
        func snap(_ nodes: UiNode...) -> UiSnapshot { UiSnapshot(nodes: nodes) }

        let either = try spec(["wait_for_button": ["DESCEND ▼", "SURFACE ▲"]], nil)
        var round = snap(makeNode("e1", "text", "SURFACE ▲"), makeNode("e2", "btn", "DESCEND ▼", enabled: false))
        #expect(evalDomWatchPredicate(either, round, nil) == nil)
        round.nodes.append(makeNode("e3", "btn", "SURFACE ▲"))
        #expect(evalDomWatchPredicate(either, round, nil)?.containsText("e3") == true)
        round.nodes[1].isEnabled = true
        #expect(evalDomWatchPredicate(either, round, nil) == nil)

        // 1. wait_for: triggers exact moment "DESCEND" button appears
        let s1 = snap(makeNode("e1", "text", "RARE · 60"))
        let appear = try spec(["wait_for": "DESCEND"], s1)
        #expect(evalDomWatchPredicate(appear, s1, s1) == nil)
        var s2 = s1
        s2.nodes.append(makeNode("e2", "btn", "DESCEND ▼"))
        #expect(evalDomWatchPredicate(appear, s2, s1) != nil)

        // 2. wait_gone: triggers exact moment countdown disappears
        let c1 = snap(makeNode("e1", "text", "descending · the clock starts in 2"))
        let gone = try spec(["wait_gone": "clock starts in"], c1)
        #expect(evalDomWatchPredicate(gone, c1, c1) == nil)
        #expect(evalDomWatchPredicate(gone, snap(), c1) != nil)

        // 3. watch_id + current_value: triggers exact moment score changes from 205 -> 290
        let g1 = snap(makeNode("e28", "text", "205"))
        let change = try spec(["watch_id": "e28", "current_value": "205"], g1)
        #expect(evalDomWatchPredicate(change, g1, g1) == nil)
        #expect(evalDomWatchPredicate(change, snap(makeNode("e28", "text", "290")), g1) != nil)

        // 4. watch_text: chat reply triggers exact moment new message arrives after our last text
        let chat1 = snap(makeNode("e10", "text", "Hey what's up"))
        let chat = try spec(["watch_text": "Hey what's up"], chat1)
        #expect(evalDomWatchPredicate(chat, chat1, chat1) == nil)
        var chat2 = chat1
        chat2.nodes.append(makeNode("e11", "text", "Yo not much, you?"))
        #expect(evalDomWatchPredicate(chat, chat2, chat1)?.containsText("Yo not much, you?") == true)

        // 5. Word-boundary guard: wait_gone "RARE" MUST NOT be blocked by "▼ rarer answers sink deeper ▼"!
        let rarer = snap(makeNode("e22", "text", "▼ rarer answers sink deeper ▼"))
        #expect(evalDomWatchPredicate(try spec(["wait_gone": "RARE"], rarer), rarer, rarer) != nil)

        // 6. Multi-target pipe/array wait_for ("DESCEND|SURFACE")
        let multi = try spec(["wait_for": "DESCEND|SURFACE"], s1)
        #expect(evalDomWatchPredicate(multi, snap(makeNode("e34", "btn", "SURFACE ▲")), s1) != nil)
    }

    @Test func scrollAutoTargetsYoutubeAccountsPopupAndDropdownOverlays() throws {
        var snap = snapshot("YouTube - Dia", "Dia.exe", 1920, 1080)
        // Simulate YouTube's right-anchored Accounts channel list popup (x=1420..1760)
        let labels = [
            "Sample Channel @SampleChannelTV", "GameSome @GameSomeTV", "Calrunner @calrunnerr", "Algorizz @Algorizz",
            "Ideali @idealii", "MinuteTale @MinuteTale.",
        ]
        for (i, label) in labels.enumerated() {
            let top = 180 + i * 68
            snap.nodes.append(UiNode(
                id: "e\(i + 10)", role: "item", name: label,
                rect: Rect(left: 1420, top: top, right: 1760, bottom: top + 60), isEnabled: true))
        }
        let popup = try resolveScrollTargetPoint(snap, id: nil, name: nil, explicit: nil)
        #expect(popup.kind == "popup_column")
        #expect((1420...1760).contains(popup.point.x))
        #expect((180...620).contains(popup.point.y))

        // Explicit (x, y) overrides auto-detection
        let given = try resolveScrollTargetPoint(snap, id: nil, name: nil, explicit: PixelPoint(300, 400))
        #expect(given.point == PixelPoint(300, 400) && given.kind == "coords")

        // Explicit menu-layer dropdown overlay takes top priority
        snap.nodes.append(UiNode(
            id: "e50", role: "list", name: "Year", rect: Rect(left: 420, top: 240, right: 620, bottom: 520),
            actions: [.scroll], isEnabled: true, layer: .menu))
        let menu = try resolveScrollTargetPoint(snap, id: nil, name: nil, explicit: nil)
        #expect(menu.kind == "overlay")
        #expect(menu.point == PixelPoint(520, 380))
    }

    // MARK: Confirmation popup

    private static let button = UiNode(
        id: "zz1", role: "btn", name: "OK", rect: Rect(left: 140, top: 140, right: 160, bottom: 160), isEnabled: true)

    private func desktop() -> UiSnapshot {
        var snap = snapshot("Notes", "Notes")
        snap.nodes = [Self.button]
        return snap
    }

    private static let pointerCalls: [(String, JSONValue)] = [
        ("click", ["x": 150, "y": 150]),
        ("click", ["x": 150, "y": 150, "right": true]),
        ("click", ["id": "zz1"]),
        ("type_text", ["id": "zz1", "text": "yes"]),
        ("toggle", ["id": "zz1"]),
        ("select", ["id": "zz1"]),
        ("expand", ["id": "zz1"]),
        ("hotkey", ["keys": "enter", "x": 150, "y": 150]),
        ("scroll", ["direction": "down", "x": 150, "y": 150]),
        ("drag", ["from_x": 10, "from_y": 10, "to_x": 150, "to_y": 150]),
        ("drag", ["from_x": 150, "from_y": 150, "to_x": 10, "to_y": 10]),
        ("relative_move", ["dx": 150, "dy": 150]),
        ("drag_drop", ["from_x": 10, "from_y": 10, "to_x": 150, "to_y": 150]),
        ("draw_strokes", ["strokes": [[[10, 10], [150, 150]]]]),
    ]

    @Test func everyPointerToolRefusesAPointOnThePopup() async throws {
        let popup = ConfirmShield.Popup(hwnd: 9, rect: Rect(left: 100, top: 100, right: 200, bottom: 200))
        for (tool, args) in Self.pointerCalls {
            let open = FakeInput()
            _ = try await run(open, tool, args, desktop())
            #expect(!open.sent.isEmpty, "\(tool) must send input without a popup")

            let blocked = FakeInput(popup: popup)
            do {
                _ = try await run(blocked, tool, args, desktop())
                Issue.record("\(tool) must be refused")
            } catch {
                #expect("\(error)".containsText("Confirm dialog"), "\(tool): \(error)")
            }
            // The observed window may come to the front, but no click, key or gesture is sent.
            #expect(blocked.sent.allSatisfy { $0.startsWith("window ") }, "\(tool): \(blocked.sent)")
        }
    }

    @Test func clickNumberRefusesAPointOnThePopup() async throws {
        let fake = FakeInput(popup: .init(hwnd: 9, rect: Rect(left: 100, top: 100, right: 200, bottom: 200)))
        let target = executor(fake)
        target.numbers.set(1, buildSomCandidates(desktop()))
        await #expect(throws: EvaError.self) {
            try await target.executeObserved(
                "click_number", ["number": 1], lastSnap: desktop(), cfg: AppConfig(), observeAfter: false, cancelHub: nil)
        }
        #expect(fake.sent.isEmpty)
    }

    @Test func everyKeyboardToolRefusesWhileThePopupHasTheKeyboard() async {
        let popup = ConfirmShield.Popup(hwnd: 9, rect: Rect(left: 100, top: 100, right: 200, bottom: 200))
        let calls: [(String, JSONValue)] = [
            ("hotkey", ["keys": "enter"]), ("escape", [:]), ("press_key", ["key": "space"]),
            ("type_text", ["text": "yes", "press_enter": true]), ("hold_key", ["key": "space"]),
            ("drag", ["from_x": 1, "from_y": 1, "to_x": 5, "to_y": 5, "modifiers": "shift"]),
        ]
        for (tool, args) in calls {
            let fake = FakeInput(popup: popup, focused: true)
            do {
                _ = try await run(fake, tool, args, desktop())
                Issue.record("\(tool) must be refused")
            } catch {
                #expect("\(error)".containsText("awaiting human approval"), "\(tool): \(error)")
            }
            #expect(fake.sent.isEmpty, "\(tool) must not even take focus from the popup: \(fake.sent)")
        }
    }

    @Test func refusesThePopupAsTheObservedWindow() async {
        // Its position is far away, so only the window id can stop these.
        let fake = FakeInput(popup: .init(hwnd: 1, rect: Rect(left: 5000, top: 5000, right: 5100, bottom: 5100)))
        for (tool, args) in Self.pointerCalls + [("hold_key", ["key": "a"]), ("hotkey", ["keys": "enter"])] {
            await #expect(throws: EvaError.self, "\(tool)") { try await run(fake, tool, args, desktop()) }
        }
        #expect(fake.sent.isEmpty)
    }

    // MARK: Routing and stopping

    @Test func typingClearsTypesAndSubmitsInOrder() async throws {
        let fake = FakeInput()
        let done = try await run(fake, "type_text", ["text": "hi", "clear": true, "press_enter": true], desktop())
        #expect(fake.sent == ["window 1 focus", "hotkey cmd+a", "type hi", "hotkey enter"])
        #expect(done.output == "Typed 2 chars + Enter")
    }

    @Test func reportsTheExactTextTheModelWasTunedOn() async throws {
        let fake = FakeInput()
        #expect(try await run(fake, "relative_move", ["dx": 5, "dy": -3], desktop()).output
            == "Moved pointer relatively by (+5,-3) over 160ms.")
        #expect(try await run(fake, "scroll", ["direction": "up"], desktop()).output
            == "Sent scroll up x6 at (1000,500) [window_center]")
        #expect(try await run(fake, "drag", ["from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4, "modifiers": "shift"], desktop()).output
            == "shift+left drag (1,2)->(3,4)")
        do {
            _ = try await run(fake, "click", ["name": "Gone"], desktop())
            Issue.record("click must fail")
        } catch {
            #expect("\(error)" == #"click target not found (id=None, name=Some("Gone")); check latest UIA IDs or pass (x,y)"#)
        }
    }

    @Test func aCancelledTaskSendsNothing() async {
        let fake = FakeInput(), target = executor(fake)
        let task = Task {
            try? await Task.sleep(for: .seconds(5))
            return try await target.executeObserved(
                "hotkey", ["keys": "enter"], lastSnap: nil, cfg: AppConfig(), observeAfter: false, cancelHub: nil)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fake.sent.isEmpty)
    }

    @Test func stopEndsAMidBatchWaitEarly() async throws {
        let hub = SteeringHub(), started = ContinuousClock.now
        hub.requestCancel()
        let done = try await run(FakeInput(), "wait", ["ms": 2500], nil, hub: hub)
        #expect(done.abortedByUser)
        #expect(ContinuousClock.now - started < .seconds(2))
        // A huge `seconds` is clamped, not multiplied past the end of the number range.
        #expect(try await run(FakeInput(), "wait", ["seconds": .uint(.max)], nil, hub: hub).output == "Slept 2500ms for UI settle")
    }
}
