import ApplicationServices
import EvaCore
import Foundation
import Testing
@testable import EvaAccessibility

private func position(_ text: String, _ needle: String) throws -> String.Index {
    try #require(text.range(of: needle, options: .literal), "\(needle) must appear").lowerBound
}

@Suite struct TypesTests {
    @Test func anExactUniqueNameBeatsAMismatchedId() throws {
        func button(_ id: String, _ name: String) -> UiNode {
            UiNode(id: id, role: "btn", name: name, actions: [.invoke], isEnabled: true)
        }
        let snap = UiSnapshot(nodes: [
            button("e10", "7"), button("e12", "9"), button("e20", "Open"), button("e21", "Open"),
        ])
        func found(_ id: String, _ name: String) -> String? { snap.findNode(id: id, name: name)?.id }
        #expect(found("e12", "7") == "e10")
        #expect(found("e12", "9") == "e12")
        // No match, or several, leaves the ID in charge.
        #expect(found("e12", "nine") == "e12")
        #expect(found("e21", "Open") == "e21")
        #expect(found("e12", "Open") == "e12")
    }

    @Test func aStaleIdNeverFallsBackToALooseNameMatch() {
        let snap = UiSnapshot(nodes: [
            UiNode(id: "e1", role: "btn", name: "Desktop - claude - 213x62", actions: [.invoke], isEnabled: true)
        ])
        #expect(snap.findNode(id: "e32", name: "1") == nil)
        #expect(snap.findNode(id: "e32", name: "claude") == nil)
        #expect(snap.findNode(id: nil, name: "1") == nil)
        #expect(snap.findNode(id: nil, name: "claude") != nil)
        #expect(snap.findNode(id: "e32", name: "desktop - claude - 213x62") != nil)
    }

    @Test func compactPromptIsConciseAndDiffsCleanly() throws {
        let snap1 = UiSnapshot(
            window: WindowInfo(
                hwnd: 1, title: "Calculator", processName: "CalculatorApp.exe",
                rect: Rect(left: 0, top: 0, right: 320, bottom: 500)),
            nodes: [
                UiNode(
                    id: "e1", role: "btn", name: "Seven", automationId: "num7Button",
                    rect: Rect(left: 10, top: 200, right: 80, bottom: 250), actions: [.invoke], isEnabled: true,
                    runtimeId: [1]),
                UiNode(
                    id: "e2", role: "text", name: "Display is 0", automationId: "CalculatorResults", value: "0",
                    rect: Rect(left: 10, top: 60, right: 300, bottom: 120), isEnabled: true, runtimeId: [2]),
            ],
            capturedMs: 12)

        let prompt = snap1.toCompactPrompt(maxNodes: 50)
        #expect(prompt.containsText("WIN: \"Calculator\""))
        #expect(prompt.containsText("e1 btn \"Seven\" @(45,225) [inv]"))
        #expect(prompt.utf8.count < 400)

        var snap2 = snap1
        snap2.nodes[1].value = "7"
        let diff = try #require(snap2.diff(from: snap1), "should produce diff")
        #expect(diff.containsText("val=\"7\""))
    }

    @Test func promptRendersBrowserTabsAndHidesOwnEvaWindow() {
        let snap = UiSnapshot(
            window: WindowInfo(
                hwnd: 10, title: "Main: (39) lofi music - YouTube", processName: "Dia.exe",
                rect: Rect(left: 0, top: 0, right: 1920, bottom: 1080), isForeground: true),
            openWindows: [
                WindowInfo(hwnd: 10, title: "Main: (39) lofi music - YouTube", processName: "Dia.exe"),
                WindowInfo(hwnd: 99, title: "Eva", processName: "eva.exe"),
            ],
            browserTabs: [
                BrowserTab(title: "WhatsApp", isSelected: false, hwnd: 10, processName: "Dia.exe"),
                BrowserTab(title: "(39) lofi music", isSelected: true, hwnd: 10, processName: "Dia.exe"),
            ],
            capturedMs: 8)
        let prompt = snap.toCompactPrompt(maxNodes: 50)
        #expect(!prompt.containsText("\"Eva\""))
        #expect(prompt.containsText("TABS: [\"WhatsApp\", \"*ACTIVE* (39) lofi music\"]"))
        #expect(scoreBrowserTabMatch("WhatsApp", ["whatsapp"]) >= 90)
        #expect(scoreBrowserTabMatch("(39) lofi music", ["lofi music"]) >= 70)

        let r1 = Rect(left: 100, top: 100, right: 200, bottom: 160)
        let r2 = Rect(left: 150, top: 120, right: 260, bottom: 200)
        let r3 = Rect(left: 300, top: 300, right: 350, bottom: 350)
        #expect(r1.area == 6000)
        #expect(r1.containsPoint(150, 130))
        #expect(!r1.containsPoint(99, 130))
        #expect(r1.intersects(r2))
        #expect(!r1.intersects(r3))
    }

    @Test func verifyLiveTargetCatchesReorderedMorphedAndProtectedControls() {
        let r = Rect(left: 100, top: 100, right: 180, bottom: 140)
        func verify(_ role: String, _ expected: String, _ live: String, _ rect: Rect, protected: Bool = false)
            -> TargetVerification {
            verifyLiveTarget(
                expectedRole: role, expectedName: expected, expectedRect: r, liveRole: role, liveName: live,
                liveRect: rect, liveEnabled: true, liveOffscreen: false, isProtected: protected)
        }
        #expect(verify("btn", "Save", "Save", r) == .matched(center: (140, 120)))
        // Moving/reordering list shifts target far away -> staleTarget
        let shifted = Rect(left: 100, top: 240, right: 180, bottom: 280)
        guard case .staleTarget = verify("btn", "Save", "Save", shifted) else {
            Issue.record("a moved target must be stale")
            return
        }
        // Button morphed into Delete -> staleTarget with destructive note
        guard case .staleTarget(let reason) = verify("btn", "Archive", "Delete forever", r) else {
            Issue.record("a renamed target must be stale")
            return
        }
        #expect(reason.containsText("destructive"))
        // Password field -> protectedField
        guard case .protectedField = verify("edit", "Password", "Password", r, protected: true) else {
            Issue.record("a password field must be protected")
            return
        }
    }

    @Test func layerFirstPromptPrioritizesOverlaysAndRedactsProtectedFields() throws {
        let snap = UiSnapshot(
            window: WindowInfo(
                hwnd: 7, title: "Account Settings", processName: "chrome.exe",
                rect: Rect(left: 0, top: 0, right: 1280, bottom: 800)),
            nodes: [
                UiNode(
                    id: "e1", role: "btn", name: "Save", rect: Rect(left: 10, top: 10, right: 90, bottom: 40),
                    actions: [.invoke], isEnabled: true),
                UiNode(
                    id: "e2", role: "edit", name: "Password", value: "super-secret-123",
                    rect: Rect(left: 10, top: 50, right: 200, bottom: 80), actions: [.value], isEnabled: true,
                    isProtected: true),
                UiNode(
                    id: "e3", role: "btn", rect: Rect(left: 220, top: 10, right: 250, bottom: 40),
                    actions: [.invoke], isEnabled: true, help: "Export CSV", ancestor: "Toolbar"),
                UiNode(
                    id: "e4", role: "btn", name: "Confirm Save",
                    rect: Rect(left: 400, top: 300, right: 520, bottom: 340), actions: [.invoke], isEnabled: true,
                    layer: .dialog, dialogTitle: "Confirm changes"),
            ],
            capturedMs: 9)

        let prompt = snap.toCompactPrompt(maxNodes: 20)
        #expect(
            try position(prompt, "[dialog] e4") < position(prompt, "e1 btn \"Save\""),
            "dialog layer must be listed before base controls:\n\(prompt)")
        #expect(prompt.containsText("help=\"Export CSV\""), "\(prompt)")
        #expect(prompt.containsText("in=\"Toolbar\""), "\(prompt)")
        #expect(prompt.containsText("val=\"[PROTECTED]\""), "\(prompt)")
        #expect(!prompt.containsText("super-secret-123"), "secret leaked in prompt:\n\(prompt)")

        var excluded = snap
        excluded.isExcludedWindow = true
        let blocked = excluded.toCompactPrompt(maxNodes: 20)
        #expect(blocked.containsText("EXCLUDED PRIVACY APP"))
        #expect(!blocked.containsText("Confirm Save"))
    }

    // Pins the exact text and JSON for one snapshot.
    @Test func promptAndJsonMatchTheSnapshot() throws {
        let json = #"{"browser_tabs":[{"hwnd":5,"is_selected":true,"title":"Docs"}],"captured_ms":42,"is_excluded_window":false,"is_sparse":true,"nodes":[{"actions":["invoke","expand"],"automation_id":"more","has_focus":false,"help":"More options","id":"e1","is_enabled":true,"is_protected":false,"name":"","rect":{"bottom":30,"left":-41,"right":0,"top":10},"role":"btn","state":"collapsed"},{"actions":["invoke"],"has_focus":true,"id":"e2","is_enabled":true,"is_protected":false,"layer":"menu","name":"Close\r\nTab","rect":{"bottom":20,"left":0,"right":10,"top":0},"role":"menu","value":"x"}],"open_windows":[{"class_name":"","hwnd":5,"is_foreground":true,"is_maximized":false,"is_minimized":false,"process_name":"Safari","rect":{"bottom":9,"left":0,"right":9,"top":0},"title":"Docs"}],"window":{"class_name":"","hwnd":5,"is_foreground":true,"is_maximized":false,"is_minimized":false,"process_name":"Safari","rect":{"bottom":9,"left":0,"right":9,"top":0},"title":"Docs"}}"#
        let snap = try JSONDecoder().decode(UiSnapshot.self, from: Data(json.utf8))
        #expect(try JSONValue(encoding: snap).jsonString == json)
        #expect(snap.toCompactPrompt(maxNodes: 1) == """
            WIN: "Docs" (Safari) [0,0..9,9]
            OPEN: ["Docs (Safari)"]
            TABS: ["*ACTIVE* Docs"]
            UI (2 nodes, 2 interactive, 42ms):
            [menu] e2 menu "Close  Tab" val="x" *FOCUS* @(5,10) [inv]
            ... (+1 more)
            [Note: UIA tree is sparse on this window; call screenshot(resolution="480p") or "720p" if you need visual inspection.]

            """)
        #expect(snap.toCompactPrompt(maxNodes: 9).containsText(
            "\ne1 btn #more help=\"More options\" (collapsed) @(-20,20) [inv,exp]\n"))
    }
}
