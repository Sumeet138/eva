import EvaAccessibility
import EvaCore
import EvaProviders
import Testing
@testable import EvaAgent

@Suite struct PlanGuardTests {
    private func snap(_ nodes: [UiNode], _ title: String, process: String = "app.exe") -> UiSnapshot {
        UiSnapshot(window: WindowInfo(hwnd: 42, title: title, processName: process), nodes: nodes)
    }

    private func btn(_ id: String, _ name: String, _ layer: UiLayer? = nil) -> UiNode {
        UiNode(id: id, role: "btn", name: name, actions: [.invoke], isEnabled: true, layer: layer)
    }

    private func haltReason(_ verdict: PlanStepVerdict) -> String? {
        if case .halt(let reason) = verdict { reason } else { nil }
    }

    @Test func postconditionHaltsOnUnexpectedDialogOrFailedExpectText() {
        let before = snap([btn("e1", "Save")], "Editor")
        let withDialog = snap([btn("e1", "Save"), btn("e2", "Overwrite?", .dialog)], "Editor")
        let step = PlannedStep(tool: "click", args: ["id": "e1"])
        #expect(haltReason(verifyStepPostcondition(step, before: before, after: withDialog, isFinalStep: false)) != nil)

        let expecting = PlannedStep(
            tool: "type_text", args: ["id": "e1", "text": "Hello", "expect_text": "Saved!"])
        #expect(haltReason(verifyStepPostcondition(expecting, before: before, after: before, isFinalStep: true)) != nil)
        let after = snap([btn("e1", "Saved!")], "Editor")
        #expect(verifyStepPostcondition(expecting, before: before, after: after, isFinalStep: true) == .continue)
    }

    @Test func quickClickPipelinesSafeNumberedClicksAndRejectsConsequentialOrCheckedSteps() {
        let s1 = PlannedStep(tool: "click", args: ["id": "e1", "name": "7"])
        let s2 = PlannedStep(tool: "click", args: ["id": "e2", "name": "Plus"])
        let send = PlannedStep(tool: "click", args: ["id": "e3", "name": "Send"])
        let checked = PlannedStep(tool: "click", args: ["id": "e1", "expect_text": "7"])
        #expect(canQuickClickNext(s1, s2, activeWindow: nil))
        #expect(!canQuickClickNext(s1, send, activeWindow: nil))
        #expect(!canQuickClickNext(checked, s2, activeWindow: nil))
    }

    @Test func windowPinnedStreamGuardHoldsClicksAfterWindowSwitchUntilRefresh() {
        var streamGuard = WindowPinnedStreamGuard(hwnd: 100)
        let open = PlannedStep(tool: "open_app", args: ["app": "Calculator"])
        let click = PlannedStep(tool: "click", args: ["id": "e1"])
        #expect(!streamGuard.shouldHoldStreamStep(click))
        streamGuard.noteDispatched(open)
        #expect(streamGuard.shouldHoldStreamStep(click))
        streamGuard.onFreshObservation(200)
        #expect(streamGuard.pinnedHwnd == 200)
        #expect(!streamGuard.shouldHoldStreamStep(click))
    }

    @Test func guessFirstPressPicksUniqueOverlapAndFlagsRisk() throws {
        let docs = snap([btn("e1", "Export Report"), btn("e2", "Delete Draft"), btn("e3", "Cancel")], "Docs")
        let export = try #require(guessFirstPress("Click Export Report", docs))
        #expect(export.elementId == "e1")
        #expect(!export.isConsequential)

        let delete = try #require(guessFirstPress("Delete the draft", docs))
        #expect(delete.elementId == "e2")
        #expect(delete.isConsequential)

        // Tie returns nil
        let tie = snap([btn("e1", "Open File"), btn("e2", "Open Folder")], "App")
        #expect(guessFirstPress("Open", tie) == nil)
        // "Open" is a stop word, so the line above never reaches the tie. This one does.
        #expect(guessFirstPress("Report draft", docs) == nil)
    }

    @Test func haltsBatchWhenBrowserDownloadsPopupOrDropdownAppearsAndBlocksDownloadQuickClick() {
        let before = snap(
            [btn("e1", "Download PDF"), btn("e2", "Download PDF")], "Tax Portal - Edge", process: "Microsoft Edge")

        // Download icon clicks must NEVER skip post-action observation via quick-click!
        let dl1 = PlannedStep(tool: "click", args: ["id": "e1", "name": "Download PDF"])
        let dl2 = PlannedStep(tool: "click", args: ["id": "e2", "name": "Download PDF"])
        #expect(isDownloadOrPopupTrigger(dl1, before))
        #expect(!canQuickClickNext(dl1, dl2, activeWindow: before))

        // When Edge's Downloads flyout pops up mid-batch, halt remaining steps immediately!
        var afterDownload = before
        afterDownload.nodes.append(btn("e99", "Open file"))
        #expect(hasBrowserDownloadsPopup(afterDownload))
        let download = verifyStepPostcondition(dl1, before: before, after: afterDownload, isFinalStep: false)
        #expect(haltReason(download)?.containsText("Downloads popup") == true)

        // Opening a dropdown menu mid-batch also halts so the agent sees & scrolls live options
        var afterMenu = before
        afterMenu.nodes.append(btn("e50", "2022", .menu))
        let menu = verifyStepPostcondition(dl1, before: before, after: afterMenu, isFinalStep: false)
        #expect(haltReason(menu)?.containsText("dropdown/menu") == true)
    }
}
