import EvaAccessibility
import Foundation

/// A screen point in global coordinates, top-left origin. JSON form is `[x, y]`.
public struct PixelPoint: Hashable, Sendable, Codable {
    public var x: Int
    public var y: Int

    public init(_ x: Int, _ y: Int) {
        self.x = x
        self.y = y
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        x = Int(try c.decode(Int32.self))
        y = Int(try c.decode(Int32.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(x)
        try c.encode(y)
    }
}

/// A `(left, top, width, height)` area of the desktop.
public struct ScreenArea: Hashable, Sendable {
    public var left: Int
    public var top: Int
    public var width: Int
    public var height: Int

    public init(left: Int, top: Int, width: Int, height: Int) {
        self.left = left
        self.top = top
        self.width = width
        self.height = height
    }
}

/// `Rect` is stored as a `[left, top, right, bottom]` array.
struct RectTuple: Codable {
    var rect: Rect

    init(_ rect: Rect) { self.rect = rect }

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        let l = Int(try c.decode(Int32.self)), t = Int(try c.decode(Int32.self))
        let r = Int(try c.decode(Int32.self)), b = Int(try c.decode(Int32.self))
        rect = Rect(left: l, top: t, right: r, bottom: b)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        for v in [rect.left, rect.top, rect.right, rect.bottom] { try c.encode(v) }
    }
}

/// Rounds to a pixel, clamping so NaN or infinity never traps.
func pixelInt(_ v: Double) -> Int {
    v.isNaN ? 0 : Int(min(max(v.rounded(), Double(Int32.min)), Double(Int32.max)))
}
