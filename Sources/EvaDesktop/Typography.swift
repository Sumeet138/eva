// Inter is shipped with the app so native overlays and the UI share metrics.
import CoreGraphics
import CoreText
import Foundation

public enum Typography {
    public static let tracking: CGFloat = -0.06

    /// One Inter weight, sizeable to any point size.
    public struct Face: @unchecked Sendable {
        let descriptor: CTFontDescriptor

        public func font(_ px: CGFloat) -> CTFont {
            CTFontCreateWithFontDescriptor(descriptor, px, nil)
        }
    }

    private static let regular = load("Inter-Regular")
    private static let semibold = load("Inter-SemiBold")

    public static func inter(_ semiboldWeight: Bool) -> Face? {
        semiboldWeight ? semibold : regular
    }

    /// The bundled app keeps the files in its resources. A build run from the source tree
    /// finds them in `Assets/fonts`.
    private static func load(_ name: String) -> Face? {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("fonts/\(name).ttf"))
            candidates.append(resources.appendingPathComponent("\(name).ttf"))
        }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        candidates.append(root.appendingPathComponent("Assets/fonts/\(name).ttf"))
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let descriptor = CTFontManagerCreateFontDescriptorFromData(data as CFData) {
                return Face(descriptor: descriptor)
            }
        }
        return nil
    }

    public static func advance(_ width: CGFloat, _ size: CGFloat) -> CGFloat {
        max(width + size * tracking, 0)
    }

    private static func glyphAdvance(_ scalar: Unicode.Scalar, _ font: CTFont) -> CGFloat {
        var units = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        var used = font
        if !CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count) {
            let text = String(scalar) as CFString
            used = CTFontCreateForString(font, text, CFRange(location: 0, length: units.count))
            _ = CTFontGetGlyphsForCharacters(used, &units, &glyphs, units.count)
        }
        return CGFloat(CTFontGetAdvancesForGlyphs(used, .horizontal, glyphs, nil, 1))
    }

    public static func measureText(_ text: String, _ px: CGFloat, _ face: Face?) -> CGFloat {
        guard let face else { return CGFloat(text.unicodeScalars.count) * px * 0.55 }
        let font = face.font(px)
        return text.unicodeScalars.reduce(0) { $0 + advance(glyphAdvance($1, font), px) }
    }

    /// Trims `text` and cuts it with an ellipsis so it is no wider than `limit`.
    public static func fit(_ text: String, _ px: CGFloat, _ face: Face?, _ limit: CGFloat) -> String {
        let text = text.trimmed()
        if measureText(text, px, face) <= limit { return text }
        let font = face?.font(px)
        var width = measureText("…", px, face)
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            width += font.map { advance(glyphAdvance(scalar, $0), px) } ?? px * 0.55
            if width > limit {
                var head = String(kept)
                while head.unicodeScalars.last?.properties.isWhitespace == true { head.unicodeScalars.removeLast() }
                return head + "…"
            }
            kept.append(scalar)
        }
        return text
    }

    /// Draws one line with its baseline at `baselineY`. The context must have a top-left origin
    /// (a flipped view, or `Pixmap.draw`).
    public static func drawText(
        in context: CGContext, _ face: Face, _ text: String, _ px: CGFloat,
        _ startX: CGFloat, _ baselineY: CGFloat, _ color: CGColor
    ) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): face.font(px),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): px * tracking,
            NSAttributedString.Key(kCTLigatureAttributeName as String): 0,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: startX, y: baselineY)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
