import EvaAccessibility
import EvaCore
import Testing

@testable import EvaAgent

struct ControllerTests {
    private func node(_ id: String, _ role: String, _ name: String, _ l: Int, _ t: Int, _ r: Int, _ b: Int) -> UiNode {
        UiNode(id: id, role: role, name: name, rect: Rect(left: l, top: t, right: r, bottom: b), actions: [.invoke],
               isEnabled: true)
    }

    private func snap(_ hwnd: Int, _ title: String, _ nodes: [UiNode]) -> UiSnapshot {
        UiSnapshot(
            window: WindowInfo(hwnd: hwnd, title: title, processName: "Dia.exe",
                               rect: Rect(left: 0, top: 0, right: 1920, bottom: 1080)),
            nodes: nodes)
    }

    @Test func whatsappMissingComposerPicksNoneOfTheseInsteadOfBrowserSearch() {
        let snap = snap(100, "WhatsApp", [
            node("e5", "edit", "Search or ask anything", 300, 18, 1200, 52),
            node("e32", "edit", "Search or start a new chat", 40, 110, 420, 148),
            node("e47", "btn", "New chat", 380, 70, 410, 100),
        ])
        let decision = Controller.decide(.voiceFinal("Type who is this", words: 4), snap, nil)
        guard case .gatherEvidence(.targetedUia(let roles, _, _), let candidates) = decision else {
            Issue.record("expected TargetedUia GatherEvidence, got \(decision)")
            return
        }
        #expect(roles.contains("edit"))
        #expect(candidates[0].isNoneOfThese, "NoneOfThese must beat search bars!")
    }

    @Test func whatsappVisibleComposerDraftsCleanlyWithoutAutoSending() {
        let snap = snap(100, "WhatsApp", [
            node("e5", "edit", "Search or ask anything", 300, 18, 1200, 52),
            node("e32", "edit", "Search or start a new chat", 40, 110, 420, 148),
            node("e68", "edit", "Type a message", 500, 980, 1750, 1030),
            node("e73", "btn", "Send", 1770, 980, 1830, 1030),
        ])
        let decision = Controller.decide(.voiceFinal("Type who is this", words: 4), snap, nil)
        guard case .executeLocal(let tool, let args, _, _, _) = decision else {
            Issue.record("expected local type_text into composer e68, got \(decision)")
            return
        }
        #expect(tool == "type_text")
        #expect(args["id"] == "e68")
        #expect(args["text"] == "who is this")
        #expect(args["press_enter"] == false)

        // Clicking Send or saying "Send" MUST NEVER be auto-dispatched from confidence alone!
        for (text, words) in [("Send", 1), ("Click Send", 2)] {
            let decision = Controller.decide(.voiceFinal(text, words: words), snap, nil)
            guard case .requireAuthorization = decision else {
                Issue.record("expected authorization for \(text), got \(decision)")
                continue
            }
        }
    }

    @Test func clicksPopularTabLocallyAndAnswersWhatsLeftWithoutPlanner() {
        let snap = snap(200, "Niko Omilana - YouTube", [
            node("e10", "btn", "Latest", 300, 340, 380, 375),
            node("e11", "btn", "Popular", 390, 340, 470, 375),
            node("e12", "btn", "Oldest", 480, 340, 560, 375),
        ])
        let decision = Controller.decide(.voiceFinal("Click Popular", words: 2), snap, nil)
        guard case .executeLocal(let tool, let args, _, let confidence, _) = decision else {
            Issue.record("expected click e11, got \(decision)")
            return
        }
        #expect(tool == "click")
        #expect(args["id"] == "e11")
        #expect(confidence >= 0.78)
        #expect(Controller.decide(.voiceFinal("What's left?", words: 2), snap, nil) == .answerStatus)
    }
}
