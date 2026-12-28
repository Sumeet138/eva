import EvaAccessibility
import EvaCore
import EvaProviders
import Foundation
import Testing
@testable import EvaAgent

private func step(_ tool: String, _ args: JSONValue = [:]) -> PlannedStep { PlannedStep(tool: tool, args: args) }

/// Test-only.
private func modelError(_ raw: String, _ model: String) -> String {
    if let quota = providerLimit(raw, model) { return quota }
    let low = raw.asciiLowercased()
    func mentions(_ phrases: String...) -> Bool { phrases.contains { low.containsText($0) } }
    if mentions(
        "network is unreachable", "connection refused", "connection reset", "dns error", "failed to connect",
        "error sending request", "no such host", "internet disconnected", "network error", "connection timed out") {
        return "Network connection weak or unavailable. Check your internet and retry."
    }
    if mentions("timeout", "timed out") {
        return "Model took too long. Check the connection or choose another model in Settings."
    }
    if mentions("unauthorized", "sign in", "not authenticated", "401", "invalid api key") {
        return "Sign in again for \(model) in Settings."
    }
    return "\(model) unavailable. Choose a working model in Settings."
}

@Suite struct HarnessTests {
    @Test func productiveTasksContinueBeyond24ButIdlePlansStop() {
        var progress = Progress()
        func stalled(_ goal: String) -> Bool { progress.stalled(goal) }
        for i in 0..<40 {
            #expect(!stalled("organize"))
            progress.observe(step("click", ["id": .int(Int64(i))]), changed: false)
        }
        for _ in 0..<3 {
            #expect(!stalled("organize"))
            progress.observe(step("inspect"), changed: false)
        }
        #expect(stalled("organize"))
        #expect(!stalled("new request"))
    }

    @Test func readinessAndStatusAreDistinct() {
        #expect(isReadyReply(#"{"done":"READY"}"#))
        #expect(!isReadyReply(#"{"tool":"click","args":{}}"#))
        #expect(!isReadyReply("not ready"))
        #expect(modelError("dns error", "Test").contains("Network"))
        #expect(!modelError("quota exceeded", "Test").contains("Network"))
        #expect(modelError("invalid model", "Test").contains("Settings"))
        #expect(publicPlan(#"{"thought":"Choose shapes","steps":["#) == "Choose shapes")
        #expect(publicPlan(#"{"thought":"Choos"#) == nil)
    }

    @Test func aMissingCanvasReportIsNotSuccess() {
        #expect(isDrawingRequest("Open paint? And draw a Lamborghini"))
        #expect(!isDrawingRequest("Open the drawer"))
        #expect(isClarificationOrIncomplete(
            "Paint is open, but I can’t draw on its canvas with the tools available in this session."))
    }

    @Test func quotaNoticesKeepTheResetTimeAndDropTheUpsell() {
        let warning = "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 1h13m56s."
        #expect(providerLimit(warning, "Antigravity")
            == "Antigravity quota reached. Resets in 1h13m56s. Switch providers or retry later.")
        #expect(providerLimit("HTTP 429 Too Many Requests", "API") != nil)
        #expect(providerLimit("invalid JSON", "API") == nil)
    }

    @Test func activityAndReplyClockAreIndependent() throws {
        var live = LiveStatus()
        live.beginTool("open_url", .null)
        #expect(live.activity == .acting)
        live.publishReply("Opened")
        let clock = live.outputClock
        let parts = clock.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        #expect(clock.count == 8 && parts.count == 3)
        #expect((0..<24).contains(try #require(parts[0])))
        #expect((0..<60).contains(try #require(parts[1])))
        #expect((0..<61).contains(try #require(parts[2])))
        live.beginTool("watch_dom", .null)
        #expect(live.activity == .watching)
        #expect(live.outputClock == clock)
        #expect(live.outputText == "Opened")
        live.beginTool("screenshot", .null)
        #expect(live.activity == .reading)
    }

    @Test func mergesMultiClauseVoiceInstructionsWithoutErasingEarlierClauses() {
        let m1 = mergeVoiceClauses("Niko Omilana", "And play his most popular video")
        let m2 = mergeVoiceClauses(m1, "And comment Good video.")
        #expect(m2 == "Niko Omilana. And play his most popular video. And comment Good video.")
        #expect(isExplicitCorrection("Actually open Spotify instead"))
        #expect(!isExplicitCorrection("And play his most popular video"))
    }

    @Test func joinVoiceNounPhraseAcrossSilence() {
        #expect(mergeVoiceClauses("Can you draw a", "car like a Lamborghini") == "Can you draw a car like a Lamborghini")
    }

    @Test func typedRefinementPreservesTheVoiceGoal() {
        var input = SteerEvent.voiceFinal("Draw a house", words: 3).inSession(1)
        var prefix = ""
        applyCumulativeVoiceUpdate(&input, &prefix, .textFinal("make it red", words: 3).inSession(2))
        #expect(input.text == "Draw a house. make it red")
    }

    @Test func multiClauseStreamingPartialsNeverEraseEarlierClause() {
        var input = SteerEvent.voiceFinal("Open Google Docs.", words: 3).inSession(10).inUtterance(1)
        var prefix = ""

        let p1 = SteerEvent.voicePartial("and type heading", delta: "and type heading", words: 3)
            .inSession(10).inUtterance(2)
        applyCumulativeVoiceUpdate(&input, &prefix, p1)
        #expect(input.text == "Open Google Docs. and type heading")

        // Second partial of utterance #2 must KEEP "Open Google Docs." intact!
        let p2 = SteerEvent.voicePartial("and type heading one what's up", delta: "one what's up", words: 6)
            .inSession(10).inUtterance(2)
        applyCumulativeVoiceUpdate(&input, &prefix, p2)
        #expect(input.text == "Open Google Docs. and type heading one what's up")

        // Explicit correction replaces cleanly
        let correction = SteerEvent.voiceFinal("Actually open YouTube instead.", words: 4).inSession(10).inUtterance(3)
        applyCumulativeVoiceUpdate(&input, &prefix, correction)
        #expect(input.text == "Actually open YouTube instead.")
        #expect(prefix.isEmpty)
    }

    @Test func flagsClarificationQuestionsAsNotCompleted() {
        #expect(isClarificationOrIncomplete("Your request ('Send') is incomplete — please specify who to send to."))
        #expect(isClarificationOrIncomplete("What would you like me to write?"))
        #expect(!isClarificationOrIncomplete("Typed and sent 'Who is this?' in WhatsApp."))
    }

    @Test func attachesCanvasAutoVisionForExcalidrawEvenWithManyToolbarNodes() {
        var snap = UiSnapshot(
            window: WindowInfo(title: "Main: Excalidraw Whiteboard", processName: "Dia.exe"),
            nodes: (0..<30).map {
                UiNode(id: "e\($0)", role: "btn", name: "Tool \($0)", actions: [.invoke], isEnabled: true)
            })
        #expect(needsCanvasVision(snap, "Draw a circle", 1))
        #expect(needsCanvasVision(snap, "Color it green", 2))

        snap.window.title = "Main: LinkedIn Feed"
        #expect(!needsCanvasVision(snap, "Scroll down", 1))
        #expect(needsCanvasVision(snap, "Highlight the setup.exe file", 1))
    }

    @Test func computesExactMsPaintPaletteSwatchCoordinates() throws {
        func node(_ name: String, _ cx: Int, _ cy: Int) -> UiNode {
            UiNode(
                id: "e1", role: "rad", name: name,
                rect: Rect(left: cx - 20, top: cy - 20, right: cx + 20, bottom: cy + 20), isEnabled: true)
        }
        let snap = UiSnapshot(nodes: [
            node("Color 1: Black", 1742, 381), node("Color 2: White", 1742, 457), node("Edit colors", 2326, 419),
        ])
        let hint = try #require(paintPaletteHint(snap))
        for swatch in ["DarkRed(1907,376)", "Brown(1907,419)", "Cream(2052,419)", "SkyBlue(2150,419)"] {
            #expect(hint.contains(swatch), "hint=\(hint)")
        }
    }

    @Test func requiresVisualVerifyForDrawingAndCanvasCreationBatchesOnly() {
        func isCreation(_ tools: [String], _ inCanvas: Bool, _ goal: String) -> Bool {
            isVisualCreationBatch(tools.map { step($0) }, inCanvas, goal)
        }
        // Any draw_strokes batch (even with trailing done!) MUST trigger visual verification
        #expect(isCreation(["click", "draw_strokes", "click", "done"], true, "Make a 3D house colored"))
        #expect(isCreation(["draw_strokes", "done"], false, "Sketch a star"))
        // Canvas drag or multi-step Blender hotkey creation triggers visual verify
        #expect(isCreation(["drag", "done"], true, "Draw a box"))
        #expect(isCreation(["hotkey", "hotkey", "hotkey", "done"], true, "Build a 3D house mesh in Blender"))
        // Non-creation 1-step canvas actions and non-canvas apps stay 0ms overhead!
        #expect(!isCreation(["hotkey", "done"], true, "Undo in Paint"))
        #expect(!isCreation(["click", "type_text", "done"], false, "Search LinkedIn"))
    }

    @Test func detectsContinuousUntilStopConversationGoals() {
        #expect(isContinuousUntilStopGoal("Text my friend Ali and hold a convo with him until I say stop"))
        #expect(isContinuousUntilStopGoal("Keep replying to him until I stop"))
        #expect(isContinuousUntilStopGoal("Keep playing Krillion until I say stop"))
        #expect(!isContinuousUntilStopGoal("Text Ali hey what's up"))
        #expect(isPlaceholderDone("..."))
        #expect(isPlaceholderDone("…"))
        #expect(isPlaceholderDone(""))
        #expect(!isPlaceholderDone("Opened Downloads."))
    }

    @Test func watermarkedPrecompactionPreservesInflightDeltaAndSkipsShortRuns() throws {
        // Short 1-turn run pays zero background compaction overhead
        let short = SessionMemory(
            turns: [SessionTurn(goal: "Open WhatsApp", summary: "Opened WhatsApp")], totalTurns: 1,
            actions: ["open_url: WhatsApp"], totalActions: 1)
        #expect(short.precompactionInput(activeGoal: "Open WhatsApp") == nil)

        // Long session builds compact digest across turns + actions
        var memory = SessionMemory(
            turns: [
                SessionTurn(goal: "Open WhatsApp", summary: "Opened WhatsApp Web tab"),
                SessionTurn(goal: "Message Saim", summary: "Sent 'meeting at 8pm' to Saim"),
                SessionTurn(goal: "Open YouTube", summary: "Playing Lofi Girl"),
                SessionTurn(goal: "Open Excalidraw", summary: "Drew architecture boxes"),
            ],
            totalTurns: 4,
            actions: [
                "open_url: WhatsApp", "type_text: meeting at 8pm", "open_url: YouTube", "draw_strokes: 2 boxes",
            ],
            totalActions: 4)
        let digest = try #require(memory.precompactionInput(activeGoal: "Color boxes"))
        #expect(digest.contains("Message Saim"))
        #expect(digest.contains("meeting at 8pm"))

        // Suppose background compaction captured turns 1..2 (actions 1..2), while turns 3..4 ran concurrently!
        memory.compacted = CompactedMemory(
            summary: "- Opened WhatsApp Web and told Saim 'meeting at 8pm'", coveredTurns: 2, coveredActions: 2,
            elapsedMs: 950)
        let rendered = memory.promptBlock(includeActions: true)
        #expect(rendered.contains("[PRE-COMPACTED SESSION SUMMARY (through turn 2)]"))
        #expect(rendered.contains("meeting at 8pm"))
        #expect(rendered.contains("[RECENT TURNS SINCE COMPACTION]"))
        #expect(rendered.contains("3. User: \"Open YouTube\""))
        #expect(rendered.contains("4. User: \"Open Excalidraw\""))
        // Turns 1..2 MUST NOT be duplicated verbatim after the summary
        #expect(!rendered.contains("1. User: \"Open WhatsApp\""))
        #expect(rendered.contains("draw_strokes: 2 boxes"))
        #expect(!rendered.contains("open_url: WhatsApp"))
    }

    @Test func computesDynamicChessBlenderAndExcalidrawLayoutHints() throws {
        // 1. Chess.com 1088x1088 square board
        let chess = UiSnapshot(
            window: WindowInfo(title: "Main: Play Chess Online - Chess.com", processName: "Dia.exe"),
            nodes: [
                UiNode(
                    id: "e16", role: "doc", name: "Chess.com", value: "https://www.chess.com/play/computer",
                    rect: Rect(left: 470, top: 90, right: 3052, bottom: 1804), isEnabled: true),
                UiNode(id: "e20", role: "img", rect: Rect(left: 916, top: 222, right: 2004, bottom: 1310), isEnabled: true),
            ])
        let ch = try #require(chessBoardHint(chess))
        for square in ["a=984", "e=1528", "2=1106", "4=834"] { #expect(ch.contains(square), "ch=\(ch)") }

        // 2. Blender workspace coords
        let blender = UiSnapshot(window: WindowInfo(
            title: "Blender 5.3.1", processName: "blender.exe", rect: Rect(left: 0, top: 0, right: 3000, bottom: 1800)))
        let bh = try #require(blenderWorkspaceHint(blender))
        #expect(bh.contains("3D Viewport=(1260,828)"), "bh=\(bh)")
        #expect(bh.contains("Scripting Text Editor=(1560,810)"), "bh=\(bh)")

        // 3. Excalidraw layout coords
        let excalidraw = UiSnapshot(
            window: WindowInfo(title: "Main: Excalidraw Whiteboard", processName: "Dia.exe"),
            nodes: [UiNode(
                id: "e16", role: "doc", name: "Excalidraw", value: "https://excalidraw.com/",
                rect: Rect(left: 470, top: 90, right: 3050, bottom: 1800), isEnabled: true)])
        let eh = try #require(excalidrawCanvasHint(excalidraw))
        #expect(eh.contains("Left slot="), "eh=\(eh)")
        #expect(eh.contains("Right slot="), "eh=\(eh)")
    }

    @Test func midTurnDomChangeNeverBreaksChainedOrSemanticWaits() {
        let semanticWait = step("wait", ["wait_for": "DESCEND ▼|SURFACE ▲", "ms": 7500])
        let cvWait = step("wait", ["until_change": true, "delay_ms": 450, "ms": 3500])
        // Standalone non-semantic wait at idx 0 converts when DOM already changed mid-turn
        #expect(shouldConvertMidTurnWait(true, 0, cvWait))
        #expect(!shouldConvertMidTurnWait(false, 0, cvWait))
        // Chained wait at idx > 0 (e.g. click -> click -> wait, or type_text -> wait) NEVER converts!
        #expect(!shouldConvertMidTurnWait(true, 1, cvWait))
        #expect(!shouldConvertMidTurnWait(true, 2, cvWait))
        // Semantic DOM predicate wait NEVER converts even at idx == 0!
        #expect(!shouldConvertMidTurnWait(true, 0, semanticWait))
        #expect(!shouldConvertMidTurnWait(true, 1, semanticWait))
    }

    @Test func chessLiveGameStateDetectsTurnAndCheckmate() {
        func text(_ name: String) -> UiNode { UiNode(id: "e1", role: "text", name: name, isEnabled: true) }
        var snap = UiSnapshot()
        #expect(chessLiveGameState(snap).contains("No readable move list"))
        snap.nodes.append(text("Starting Position"))
        #expect(chessLiveGameState(snap).contains("WHITE TO MOVE NOW"))
        snap.nodes.append(text("1."))
        #expect(chessLiveGameState(snap).contains("Incomplete row"))

        snap.nodes = ["1.", "e4", "c5", "2.", "Bc4"].map(text)
        #expect(chessLiveGameState(snap).contains("White 'Bc4'"))

        snap.nodes.append(text("Nc6"))
        let state = chessLiveGameState(snap)
        #expect(state.contains("WHITE TO MOVE NOW"), "st=\(state)")
        #expect(state.contains("Nc6"), "st=\(state)")

        snap.nodes.append(text("Rematch"))
        #expect(chessLiveGameState(snap).contains("GAME OVER"))
    }

    @Test func rejectsPrematureChessDoneUntilGameOverVisible() {
        var snap = UiSnapshot(
            window: WindowInfo(title: "Main: Play Chess Online - Chess.com", processName: "Dia.exe"))
        #expect(shouldRejectPrematureChessDone(snap, "Checkmate the bot as fast as you can"))
        #expect(!shouldRejectPrematureChessDone(snap, "Open Chess.com"))
        #expect(!shouldRejectPrematureChessDone(snap, "Estimate window size"))

        snap.nodes.append(UiNode(id: "e50", role: "btn", name: "Rematch", isEnabled: true))
        #expect(!shouldRejectPrematureChessDone(snap, "Checkmate the bot as fast as you can"))
    }

    @Test func rejectsZeroActionHallucinatedDoneForActionGoals() {
        #expect(shouldRejectUnexecutedDone(
            "Open https://github.com/Sumeet138/eva, scroll down 600px, click the Issues tab, then click Code",
            "Scrolled down and back up, opened Issues, then returned to Code."))
        #expect(shouldRejectUnexecutedDone(
            "Calculate 7 times 8 by clicking buttons in Calculator", "The result is 56."))
        #expect(!shouldRejectUnexecutedDone("Reply with a short greeting only, no desktop actions needed", "Hello!"))
        #expect(!shouldRejectUnexecutedDone("What's on screen right now?", "GitHub is open."))
        #expect(!shouldRejectUnexecutedDone("Open Paint", "Opened Paint."))
        #expect(!shouldRejectUnexecutedDone(
            "Click the missing button", "Could not find that button; please clarify."))
    }

    @Test func offlineRetriesAreBoundedAndNeverReplayActions() {
        func retries(_ d: FailureDiagnosis, _ attempts: Int, _ round: Int, _ dispatched: Int) -> Bool {
            shouldRetryInitialTurn(d, attempts: attempts, round: round, dispatched: dispatched)
        }
        for n in 0..<3 { #expect(retries(.offline, n, 1, 0)) }
        #expect(!retries(.offline, 3, 1, 0))
        #expect(!retries(.offline, 0, 1, 1))
        #expect(!retries(.offline, 0, 2, 0))
        for reason in [FailureDiagnosis.invalidModel, .authRequired, .quotaExceeded] {
            #expect(!retries(reason, 0, 1, 0))
        }
    }
}
