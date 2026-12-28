import Testing
@testable import EvaDesktop

private func p(_ x: Int, _ y: Int) -> PixelPoint { PixelPoint(x, y) }

// Serialized: the held-input registry is process-wide.
@Suite(.serialized) struct InputTests {
    @Test func parsesMouseButtonsAndExactRelativeDragDeltas() {
        #expect(MouseButton.fromStrLoose("middle") == .middle)
        #expect(MouseButton.fromStrLoose("MMB") == .middle)
        #expect(MouseButton.fromStrLoose("wheel") == .middle)
        #expect(MouseButton.fromStrLoose("right") == .right)
        #expect(MouseButton.fromStrLoose("left") == .left)

        let steps = computeRelativeDragSteps(247, -113, 30)
        #expect(steps.count == 30)
        #expect(steps.map(\.x).reduce(0, +) == 247)
        #expect(steps.map(\.y).reduce(0, +) == -113)
    }

    @Test func generatesSmoothCurvesEllipsesAndStarsForPaint() {
        let curve = catmullRomResample([p(100, 100), p(150, 60), p(200, 100), p(250, 60)], 10.0)
        #expect(curve.count >= 15)
        #expect(curve.first == p(100, 100))
        #expect(curve.last == p(250, 60))

        let oval = generateEllipsePoints(500, 500, 80, 60, 24)
        #expect(oval.count == 25)
        #expect(oval.first == oval.last)

        let star = generateStarPoints(500, 500, 60, 25, 5)
        #expect(star.count == 11)
        #expect(star.first == star.last)
    }

    @Test func easedRelativeStepsPreserveExactTotalAndPointerGuardBlocksIndependentMode() {
        let steps = computeEasedRelativeSteps(317, -149, 28, .easeInOut)
        #expect(steps.count == 28)
        #expect(steps.map(\.x).reduce(0, +) == 317)
        #expect(steps.map(\.y).reduce(0, +) == -149)
        #expect(EaseCurve.fromStrLoose("ease_in_out") == .easeInOut)

        #expect(throws: (any Error).self) { try ensureForegroundPointerAllowed(true, "drag") }
        #expect(throws: Never.self) { try ensureForegroundPointerAllowed(false, "drag") }

        // Registry tracking + emergency release leaves zero held inputs.
        trackKeyDown(56)
        trackButtonDown(.middle)
        #expect(heldInputsCount() == (1, 1))
        // Records what would be released instead of posting events to this machine.
        var posted: ([UInt16], [MouseButton]) = ([], [])
        let released = emergencyReleaseAllInputs(release: { posted = ($0, $1) })
        #expect(released == (1, 1))
        #expect(heldInputsCount() == (0, 0))
        #expect(posted.0 == [56] && posted.1 == [.middle])
    }

    @Test func parsesMacShortcuts() throws {
        #expect(try parseKeys("cmd+shift+[") == [55, 56, 33])
        #expect(try parseKeys("Command+C") == [55, 8])
        #expect(try parseKeys("cmd++") == [55, 24])
        #expect(try parseKeys("ctrl+option+delete") == [59, 58, 51])
        #expect(throws: (any Error).self) { try parseKeys("cmd+nope") }
        #expect(throws: (any Error).self) { try parseKeys("") }
        let names = "abcdefghijklmnopqrstuvwxyz0123456789".map(String.init)
        let codes = Set(names.compactMap(keyCode))
        #expect(codes.count == 36)
        for name in ["volume_up", "volume_down", "mute", "play_pause", "media_next", "media_prev"] {
            #expect(mediaKey(name) != nil, "\(name)")
        }
    }
}
