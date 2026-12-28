import EvaCore
import Foundation
import Testing
@testable import EvaAccessibility

@Suite struct EngineTests {
    @Test func documentLinksAndMultipleDownloadButtonsAreNeverDroppedByBudgetRules() {
        func node(_ role: String, _ name: String, _ value: String? = nil) -> UiNode {
            UiNode(id: "e1", role: role, name: name, value: value, isEnabled: true)
        }
        #expect(isPrimaryActionName("Download"))
        #expect(isPrimaryActionName("Download PDF"))
        #expect(isPrimaryActionName("Export as DOCX"))
        #expect(isDocumentOrDownloadNode(
            node("link", "Q4 Financial Report.pdf", "https://example.com/files/q4-report.pdf")))
        #expect(isDocumentOrDownloadNode(node("link", "Lecture 3 Notes", "https://portal.edu/dl/lecture3.docx")))
        #expect(isDocumentOrDownloadNode(node("btn", "Download")))
        #expect(!isDocumentOrDownloadNode(node("btn", "Snooze thread")))
    }

    @Test func rolesMapToTheNamesTheAgentAlreadyKnows() {
        for (role, subrole, short) in [
            ("AXButton", "", "btn"),
            ("AXCheckBox", "AXSwitch", "chk"),
            ("AXRadioButton", "AXTabButton", "tab"),
            ("AXTextField", "AXSecureTextField", "edit"),
            ("AXPopUpButton", "", "combo"),
            ("AXWebArea", "", "doc"),
            ("AXSomethingNew", "", "custom"),
        ] {
            #expect(shortRole(role, subrole) == short, "\(role)/\(subrole)")
        }
    }

    @Test func clippingKeepsNegativeCoordinatesFromADisplayOnTheLeft() {
        let window = Rect(left: -1440, top: -200, right: -40, bottom: 700)
        let scroll = Rect(left: -1300, top: 0, right: 100, bottom: 5000)
        let clip = intersect(window, scroll)
        #expect(clip == Rect(left: -1300, top: 0, right: -40, bottom: 700))
        #expect(!rectIntersectsViewport(Rect(left: 200, top: 10, right: 260, bottom: 40), clip))
    }

    @Test func exactBrowserNamesOnly() {
        #expect(isBrowserProcess("Google Chrome") && isBrowserProcess("Safari"))
        #expect(!isBrowserProcess("Obsidian") && !isBrowserProcess("Finder"))
    }

    @Test(.enabled(if: !AX.trusted(), "needs a process without Accessibility access"))
    func missingPermissionIsAnErrorNotAnEmptyScreen() {
        #expect { try Backend().snapshot(hwnd: nil, maxNodes: 50, observeOnly: false) } throws: {
            "\($0)".containsText("Accessibility")
        }
    }

    // MARK: More cases

    @Test func brokenGeometryFromAnAppIsClampedNotACrash() {
        let rect = AX.rect(CGPoint(x: Double.nan, y: -0.5), CGSize(width: 10, height: Double.infinity))
        #expect(rect == Rect(left: 0, top: -1, right: 0, bottom: Int(Int32.max)))
    }

    @Test func numbersAndBooleansAreNotMixedUp() {
        #expect(AX.asInt(true as CFBoolean) == nil && AX.asFlag(1 as CFNumber) == nil)
        #expect(AX.asInt(1.0 as CFNumber) == 1 && AX.asInt(1.5 as CFNumber) == nil)
        #expect(AX.asText("  hi\n" as CFString) == "hi" && AX.asText(" " as CFString) == nil)
    }

    @Test func aSlowCallTimesOutAndACancelledCallReturnsAtOnce() async {
        let engine = UiaEngine.start()
        let release = DispatchSemaphore(value: 0)
        await #expect(throws: EvaError("UIA stuck timed out after 30ms")) {
            try await engine.run("stuck", limitMs: 30) { _ in release.wait() }
        }
        let task = Task { try await engine.run("queued", limitMs: 60_000) { _ in 1 } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        release.signal()
        await #expect(throws: Never.self) { try await engine.run("next", limitMs: 60_000) { _ in } }
    }

    @Test func anUnknownElementIsReportedNotGuessed() async throws {
        let engine = UiaEngine.start()
        await #expect(throws: EvaError("element 'e9' not in latest UI snapshot")) { try await engine.invoke("e9") }
        let verified = try await engine.verifyTarget("e9", expectedRole: "btn", expectedName: "", expectedRect: Rect())
        #expect(verified == .notCached)
    }
}
