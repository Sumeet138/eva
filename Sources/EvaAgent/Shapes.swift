import EvaCore
import EvaDesktop
import EvaProviders

/// Turns drawn geometry into the native shape tools of a canvas app.
enum Shapes {
    private static func key(_ name: String) -> PlannedStep { PlannedStep(tool: "hotkey", args: ["keys": .string(name)]) }

    private static func bounds(_ points: [PixelPoint]) -> (left: Int, top: Int, right: Int, bottom: Int)? {
        guard let first = points.first else { return nil }
        return points.reduce((first.x, first.y, first.x, first.y)) {
            (min($0.0, $1.x), min($0.1, $1.y), max($0.2, $1.x), max($0.3, $1.y))
        }
    }

    /// The tool key: `l` line, `r` rectangle, `o` ellipse.
    private static func classify(_ points: [PixelPoint]) -> String? {
        if points.count == 2 { return "l" }
        guard points.first == points.last, let (left, top, right, bottom) = bounds(points),
              left != right, top != bottom
        else { return nil }
        let corners = [PixelPoint(left, top), PixelPoint(left, bottom), PixelPoint(right, top), PixelPoint(right, bottom)]
        if points.count == 5 && corners.allSatisfy(points.contains)
            && zip(points, points.dropFirst()).allSatisfy({ $0.x == $1.x || $0.y == $1.y }) { return "r" }
        let isEllipse = points.count >= 12 && points.allSatisfy { p in
            let a = Double(2 * p.x - left - right) / Double(right - left)
            let b = Double(2 * p.y - top - bottom) / Double(bottom - top)
            return abs(a * a + b * b - 1) < 0.25
        }
        if isEllipse { return "o" }
        return points.count <= 7 ? "l" : nil
    }

    /// Translate geometric strokes into editable native elements. Leave organic curves to the pen.
    static func native(_ steps: [PlannedStep], _ goal: String) -> [PlannedStep] {
        let low = goal.asciiLowercased()
        if ["freehand", "pen tool", "pencil", "hand drawn"].contains(where: { low.containsText($0) }) { return steps }
        return steps.flatMap { step -> [PlannedStep] in
            guard step.tool == "draw_strokes", let paths = try? parseDrawStrokesArgs(step.args),
                  paths.count <= 64, paths.contains(where: { classify($0) != nil })
            else { return [step] }

            var out = [key("escape")]
            for path in paths {
                guard let tool = classify(path) else {
                    out.append(key("p"))
                    out.append(PlannedStep(tool: "draw_strokes", args: [
                        "strokes": strokesJSON([path]), "smooth": step.args["smooth"] ?? .null,
                    ]))
                    continue
                }
                func drag(_ from: PixelPoint, _ to: PixelPoint) {
                    if from == to { return }
                    out.append(key(tool))
                    out.append(PlannedStep(tool: "drag", args: [
                        "from_x": .int(Int64(from.x)), "from_y": .int(Int64(from.y)),
                        "to_x": .int(Int64(to.x)), "to_y": .int(Int64(to.y)),
                        "steps": 5, "step_ms": 4, "hold_ms": 18,
                    ]))
                }
                if tool == "l" {
                    for (a, b) in zip(path, path.dropFirst()) { drag(a, b) }
                } else if let b = bounds(path) {
                    drag(PixelPoint(b.left, b.top), PixelPoint(b.right, b.bottom))
                }
            }
            out.append(key("escape"))
            return out
        }
    }
}
