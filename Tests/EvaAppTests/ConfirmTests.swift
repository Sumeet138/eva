import CoreGraphics
import EvaCore
import EvaDesktop
import Foundation
import Testing
@testable import EvaApp

private final class FakeVoice: ConfirmVoice {
    var isListening = false
    var isReady = true
    var confirmTranscript = ""
    var calls: [String] = []

    func setConfirmIntercept(_ active: Bool) { calls.append("intercept \(active)") }
    func startListening() { calls.append("start") }
    func stopListening() { calls.append("stop") }
}

private let request = ConfirmRequest(action: "Clicking \"Comment\"", target: "Avengers: Doomsday — YouTube", detail: "")

/// Serialized because the confirm window id is process-wide.
@Suite(.serialized)
struct ConfirmTests {
    @Test func voiceYesNoAndBypassPhrasesClassifyAccurately() {
        for yes in ["Yes", "yeah go ahead", "allow it", "approve", "send it", "okay"] {
            #expect(classifyVoiceApproval(yes) == .approved, "\(yes)")
        }
        for no in ["No", "nope", "cancel", "deny", "stop", "don't do it", "never mind"] {
            #expect(classifyVoiceApproval(no) == .denied, "\(no)")
        }
        for bypass in ["bypass all", "always allow", "stop asking", "bypass permissions"] {
            #expect(classifyVoiceApproval(bypass) == .bypassAll, "\(bypass)")
        }
        #expect(classifyVoiceApproval("um let me see") == nil)
        #expect(classifyVoiceApproval("Don’t, please.") == .denied)
        #expect(classifyVoiceApproval("  ?! ") == nil)
    }

    @Test func rendersDarkMonotoneConfirmCardAndClearsHwndGuard() throws {
        let image = try #require(renderConfirmCard(request, scale: 1.5, hover: .allow, voiceListening: true, heard: ""))
        #expect(image.width == Int((cardW * 1.5).rounded()))
        #expect(image.height == Int((cardH * 1.5).rounded()))

        setConfirmDialogHwnd(0x7777)
        do {
            let guardian = ConfirmGuard(voice: nil, startedMicTemporarily: false)
            withExtendedLifetime(guardian) { #expect(confirmDialogHwnd() == 0x7777) }
        }
        #expect(confirmDialogHwnd() == 0)
    }

    @Test func theAllowPillIsDrawnWhereItIsHit() throws {
        let image = try #require(renderConfirmCard(request, scale: 1, hover: .none, voiceListening: false, heard: ""))
        let data = try #require(image.dataProvider?.data as Data?)
        // Rows are stored top first.
        let allow = btnRects().allow
        let offset = Int(allow.minY + 4) * image.bytesPerRow + Int(allow.midX) * 4
        #expect(Array(data[offset..<offset + 3]) == [236, 236, 240])
    }

    @Test func buttonsAndKeysDecide() {
        let rects = btnRects()
        #expect(hitTest(rects.allow.midX, rects.allow.midY) == .allow)
        #expect(hitTest(rects.deny.midX, rects.deny.midY) == .deny)
        #expect(hitTest(rects.bypass.midX, rects.bypass.midY) == .bypassAll)
        #expect(hitTest(200, 20) == .none)
        #expect(outcomeForKey("Y", keyCode: 16) == .approved)
        #expect(outcomeForKey("n", keyCode: 45) == .denied)
        #expect(outcomeForKey("\u{1b}", keyCode: 53) == .denied)
        #expect(outcomeForKey("x", keyCode: 7) == nil)

        let state = ConfirmState(request, voice: nil, hub: nil)
        state.clicked(200, 20)
        #expect(state.outcome == nil)
        state.clicked(rects.allow.midX, rects.allow.midY)
        state.decide(.denied)
        #expect(state.outcome == .approved)
        state.close()
    }

    @Test func speechDecidesAndTheMicrophoneIsRestored() {
        let voice = FakeVoice()
        let state = ConfirmState(request, voice: voice, hub: nil)
        #expect(state.voiceListening)
        state.tick(escDown: false)
        #expect(state.outcome == nil)
        voice.confirmTranscript = "um let me see"
        state.tick(escDown: false)
        #expect(state.heard == "um let me see" && state.outcome == nil)
        voice.confirmTranscript = "go ahead"
        state.tick(escDown: false)
        #expect(state.outcome == .approved)
        state.close()
        #expect(voice.calls == ["intercept true", "start", "intercept false", "stop"])
    }

    @Test func aMicrophoneAlreadyInUseIsLeftOnAndAnUnreadyOneStaysOff() {
        let listening = FakeVoice()
        listening.isListening = true
        ConfirmState(request, voice: listening, hub: nil).close()
        #expect(listening.calls == ["intercept true", "intercept false"])
        let unready = FakeVoice()
        unready.isReady = false
        let state = ConfirmState(request, voice: unready, hub: nil)
        #expect(!state.voiceListening)
        state.close()
        #expect(unready.calls == ["intercept true", "intercept false"])
    }

    @Test func escAndStopDeny() {
        let state = ConfirmState(request, voice: nil, hub: nil)
        state.tick(escDown: true)
        #expect(state.outcome == .denied)
        let hub = SteeringHub()
        let stopped = ConfirmState(request, voice: nil, hub: hub)
        hub.requestCancel()
        stopped.tick(escDown: false)
        #expect(stopped.outcome == .denied)
    }

    @Test func bodyAndTruncation() {
        #expect(ConfirmRequest(action: " Send ", target: " ", detail: "").formatBody() == "Action: Send\nTarget: Active window")
        #expect(ConfirmRequest(action: "a", target: "b", detail: "c").formatBody() == "Action: a\nTarget: b\nDetails: c")
        let cut = truncateToWidth(String(repeating: "wide ", count: 60), 100, 12, nil)
        #expect(cut.hasSuffix("…") && cut.count < 40)
        #expect(truncateToWidth("short", 100, 12, nil) == "short")
    }
}
