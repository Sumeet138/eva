import EvaProviders
import Testing
@testable import EvaAgent

@Suite struct ShapesTests {
    @Test func nativeGeometryAndPenOverride() {
        let plan = [PlannedStep(tool: "draw_strokes", args: [
            "strokes": [[[0, 0], [80, 0], [80, 60], [0, 60], [0, 0]], [[0, 0], [40, -20], [80, 0], [0, 0]]],
            "shapes": [["type": "circle", "cx": 15, "cy": 20, "rx": 10, "ry": 10]],
        ])]
        let built = Shapes.native(plan, "draw a building")
        #expect(built.filter { $0.tool == "drag" }.count == 5)
        #expect(Shapes.native(plan, "use the pen tool").count == 1)
    }
}
