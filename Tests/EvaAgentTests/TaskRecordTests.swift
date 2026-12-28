import EvaCore
import Testing
@testable import EvaAgent

@Suite struct TaskRecordTests {
    @Test func youtubeCommentPauseFillsDraftVerbatimWithoutCreatingDuplicateTask() throws {
        let u1 = SteerEvent.voicePartial(
            "Open YouTube and find Niko", delta: "Open YouTube and find Niko", words: 5)
            .inSession(1).inUtterance(1).withRevision(1)
        var rec = TaskRecord.fromUtterance(u1)

        // Revision 2 of the SAME utterance updates in place (still 1 utterance, never duplicated!)
        rec.ingestUtterance(
            .voiceFinal("Open YouTube and find Niko Omilana's most popular video and comment", words: 11)
                .inSession(1).inUtterance(1).withRevision(2))
        #expect(rec.sourceUtterances.count == 1)
        #expect(rec.constraints.contains { $0.containsText("Popular") })
        #expect(rec.draft?.awaitingBody == true && rec.draft?.kind == .comment)

        // Bind selected video & pause, then user says "Good video." -> fills exact draft slot!
        rec.bindTarget(
            hwnd: 10, processName: "Dia.exe", windowTitle: "Niko Omilana - YouTube",
            entityIdentity: "Niko Omilana: Most Popular Video")
        let u2 = SteerEvent.voiceFinal("Good video.", words: 2).inSession(1).inUtterance(2)
        let filled = rec.tryFillPendingDraft(u2)
        #expect(filled)
        #expect(rec.draft?.text == "Good video.")
        #expect(rec.draft?.authorizedToSend == false)

        // User says "Wait, pause it." -> holds draft unsent; "What's left?" reports status clearly!
        rec.holdOutgoingDraft()
        rec.recordVerification(.verified, evidence: "Popular tab selected on Niko Omilana")
        let report = rec.statusReport()
        #expect(report.containsText("Niko Omilana"))
        #expect(report.containsText("Good video."))
        #expect(report.containsText("held"))
    }

    @Test func whatsappDraftSendBlocksIfUserSwitchesChatsOrStartsUnrelatedTask() {
        let ev = SteerEvent.voiceFinal("Type 'Who is this?' in this WhatsApp chat.", words: 8)
            .inSession(2).inUtterance(1)
        var rec = TaskRecord.fromUtterance(ev)
        rec.bindTarget(hwnd: 50, processName: "Dia.exe", windowTitle: "WhatsApp", entityIdentity: "Ahmed")
        #expect(rec.draft?.text == "Who is this?")
        #expect(rec.draft?.authorizedToSend == false)

        // Switching chats before "Send." invalidates target binding and refuses to send!
        #expect(
            rec.authorizeStandaloneSend(currentHwnd: 50, currentEntity: "Work Group")
                == .targetInvalidated(expected: "Ahmed", actual: "Work Group"))

        // Re-binding on correct chat allows standalone Send cleanly
        rec.bindTarget(hwnd: 50, processName: "Dia.exe", windowTitle: "WhatsApp", entityIdentity: "Ahmed")
        #expect(
            rec.authorizeStandaloneSend(currentHwnd: 50, currentEntity: "Ahmed")
                == .authorized(draftText: "Who is this?", targetIdentity: "Ahmed"))

        // New unrelated task NEVER inherits Ahmed or send authorization!
        rec.resetForUnrelatedTask(.voiceFinal("Open Calculator", words: 2).inSession(2).inUtterance(2))
        #expect(rec.boundTarget == nil)
        #expect(rec.draft == nil)
    }

    @Test func tracksExactCanvasShapeGeometryEdgesAndLabelsForConnectorsAndZOrder() {
        var rec = TaskRecord.fromUtterance(.voiceFinal("Build two boxes OpenAI and Anthropic", words: 6))
        rec.recordCanvasDrag("Rectangle", x0: 1020, y0: -1330, x1: 1660, y1: -920)
        rec.attachCanvasLabel(clickXY: (1120, -1140), text: "OpenAI")
        rec.recordCanvasDrag("Rectangle", x0: 1850, y0: -1330, x1: 2490, y1: -920)
        rec.attachCanvasLabel(clickXY: (1940, -1140), text: "Anthropic")
        rec.recordCanvasDrag("Ellipse", x0: 850, y0: -1600, x1: 2640, y1: -760)

        let block = rec.toPromptBlock()
        #expect(block.containsText("Rectangle \"OpenAI\" [1020,-1330..1660,-920]"))
        #expect(block.containsText("R=(1660,-1125)"))
        #expect(block.containsText("Rectangle \"Anthropic\" [1850,-1330..2490,-920]"))
        #expect(block.containsText("L=(1850,-1125)"))
        #expect(block.containsText("Ellipse [850,-1600..2640,-760]"))

        rec.clearCanvasShapes()
        #expect(!rec.toPromptBlock().containsText("RECENT CANVAS SHAPES"))
    }

    @Test func jsonUsesTheFieldNamesAndNulls() throws {
        var rec = TaskRecord.fromUtterance(.voiceFinal("Leave a comment", words: 3))
        let json = try JSONValue(encoding: rec)
        #expect(json["bound_target"] == .null)
        #expect(json["draft"]?["kind"] == "comment")
        #expect(json["draft"]?["text"] == .null)
        #expect(json["source_utterances"]?[0]?["session"] == .null)
        #expect(json["verification_state"] == "executed")
        #expect(try json.decode(TaskRecord.self) == rec)

        // Older records have no shapes. A shape without a label has no label field.
        var old = try #require(json.objectValue)
        old["canvas_shapes"] = nil
        #expect(try JSONValue.object(old).decode(TaskRecord.self) == rec)
        rec.recordCanvasDrag("Line", x0: 0, y0: 0, x1: 50, y1: 0)
        let shape = try JSONValue(encoding: rec)["canvas_shapes"]?[0]
        #expect(shape == ["kind": "Line", "left": 0, "top": 0, "right": 50, "bottom": 0])
    }
}
