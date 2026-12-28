// Set-of-Mark numbered badges (`#1..#48`) stamped onto model-bound screenshots, so small models
// pick `#7` instead of guessing coordinates.
import CoreGraphics
import EvaAccessibility
import EvaCore
import Foundation

public let maxSomBadges = 48

public struct SomCandidate: Equatable, Sendable {
    public var index: Int
    public var elementId: String
    public var name: String
    public var role: String
    /// Screen coordinates.
    public var rect: Rect

    public init(index: Int = 0, elementId: String, name: String, role: String, rect: Rect) {
        self.index = index
        self.elementId = elementId
        self.name = name
        self.role = role
        self.rect = rect
    }

    public var center: PixelPoint {
        PixelPoint((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2)
    }
}

private func blendPixel(_ data: inout [UInt8], _ i: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) {
    if a == 255 {
        data[i] = r
        data[i + 1] = g
        data[i + 2] = b
        data[i + 3] = 255
    } else if a > 0 {
        let aa = UInt32(a), ia = 255 - UInt32(a)
        data[i] = UInt8((UInt32(r) * aa + UInt32(data[i]) * ia) / 255)
        data[i + 1] = UInt8((UInt32(g) * aa + UInt32(data[i + 1]) * ia) / 255)
        data[i + 2] = UInt8((UInt32(b) * aa + UInt32(data[i + 2]) * ia) / 255)
        data[i + 3] = 255
    }
}

private typealias Tint = (r: UInt8, g: UInt8, b: UInt8, a: UInt8)

private func clampedCorners(_ pixmap: Pixmap, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> (lx: Int, ty: Int, rx: Int, by: Int) {
    let w = pixmap.width - 1, h = pixmap.height - 1
    return (min(max(x0, 0), w), min(max(y0, 0), h), min(max(x1, 0), w), min(max(y1, 0), h))
}

private func fillRectFast(_ pixmap: inout Pixmap, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ c: Tint) {
    let (lx, ty, rx, by) = clampedCorners(pixmap, x0, y0, x1, y1)
    if rx < lx || by < ty { return }
    let stride = pixmap.width * 4
    for y in ty...by {
        for x in lx...rx { blendPixel(&pixmap.data, y * stride + x * 4, c.r, c.g, c.b, c.a) }
    }
}

private func strokeRectFast(_ pixmap: inout Pixmap, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ c: Tint) {
    let (lx, ty, rx, by) = clampedCorners(pixmap, x0, y0, x1, y1)
    if rx <= lx || by <= ty { return }
    let stride = pixmap.width * 4
    for x in lx...rx {
        blendPixel(&pixmap.data, ty * stride + x * 4, c.r, c.g, c.b, c.a)
        blendPixel(&pixmap.data, by * stride + x * 4, c.r, c.g, c.b, c.a)
    }
    for y in stride2(ty + 1, by) {
        blendPixel(&pixmap.data, y * stride + lx * 4, c.r, c.g, c.b, c.a)
        blendPixel(&pixmap.data, y * stride + rx * 4, c.r, c.g, c.b, c.a)
    }
}

private func stride2(_ from: Int, _ to: Int) -> Range<Int> { from..<max(from, to) }

/// Where one badge goes, in image pixels.
struct SomBadge {
    var candidate: SomCandidate
    var target: CGRect
    var pill: CGRect
}

func placeSomBadges(
    _ width: Int, _ height: Int, _ origin: PixelPoint, _ size: (width: Int, height: Int),
    _ candidates: [SomCandidate], _ face: Typography.Face?
) -> [SomBadge] {
    let (w, h) = (CGFloat(width), CGFloat(height))
    let sx = w / CGFloat(size.width), sy = h / CGFloat(size.height)
    let fontSize = min(max(w / 58, 10.5), 14)
    let padX: CGFloat = 4, padY: CGFloat = 2
    var placed: [SomBadge] = []

    for candidate in candidates.prefix(maxSomBadges) {
        let rx = CGFloat(candidate.rect.left - origin.x) * sx
        let ry = CGFloat(candidate.rect.top - origin.y) * sy
        let rw = CGFloat(max(candidate.rect.right - candidate.rect.left, 1)) * sx
        let rh = CGFloat(max(candidate.rect.bottom - candidate.rect.top, 1)) * sy
        if rx + rw < 0 || ry + rh < 0 || rx > w || ry > h { continue }

        let number = placed.count + 1
        let textW = Typography.measureText("\(number)", fontSize, face)
        let bw = max(textW + padX * 2, 15)
        let bh = max(fontSize + padY * 2, 14)
        let bx = min(max(rx, 1), max(w - bw - 1, 1))
        var by = min(max(ry, 1), max(h - bh - 1, 1))
        if placed.contains(where: {
            bx < $0.pill.minX + $0.pill.width && bx + bw > $0.pill.minX
                && by < $0.pill.minY + $0.pill.height && by + bh > $0.pill.minY
        }) {
            by = min(by + bh + 1, max(h - bh - 1, 1))
        }

        var assigned = candidate
        assigned.index = number
        placed.append(SomBadge(candidate: assigned, target: CGRect(x: rx, y: ry, width: rw, height: rh),
                               pill: CGRect(x: bx, y: by, width: bw, height: bh)))
    }
    return placed
}

/// Stamps numbered pills onto an in-memory image and returns the badges in 1...N order.
@discardableResult
public func stampSetOfMarkOnPixmap(
    _ pixmap: inout Pixmap, _ origOrigin: PixelPoint, _ origSize: (width: Int, height: Int), _ candidates: [SomCandidate]
) -> [SomCandidate] {
    if origSize.width <= 0 || origSize.height <= 0 { return [] }
    let face = Typography.inter(true)
    let fontSize = min(max(CGFloat(pixmap.width) / 58, 10.5), 14)
    let badges = placeSomBadges(pixmap.width, pixmap.height, origOrigin, origSize, candidates, face)
    func r(_ v: CGFloat) -> Int { pixelInt(Double(v)) }

    for badge in badges {
        let t = badge.target, p = badge.pill
        // Target outline (amber)
        strokeRectFast(&pixmap, r(t.minX), r(t.minY), r(t.minX + t.width), r(t.minY + t.height), (245, 158, 11, 185))
        // Dark pill, bright yellow border, white number
        let (x0, y0, x1, y1) = (r(p.minX), r(p.minY), r(p.minX + p.width), r(p.minY + p.height))
        fillRectFast(&pixmap, x0, y0, x1, y1, (15, 23, 42, 235))
        strokeRectFast(&pixmap, x0, y0, x1, y1, (250, 204, 21, 255))
        if let face {
            let label = "\(badge.candidate.index)"
            let textX = (p.minX + (p.width - Typography.measureText(label, fontSize, face)) * 0.5).rounded()
            let baseline = (p.minY + 2 + fontSize * 0.82).rounded()
            pixmap.draw { Typography.drawText(in: $0, face, label, fontSize, textX, baseline, rgba(255, 255, 255)) }
        }
    }
    return badges.map(\.candidate)
}

/// Stamps badges onto a JPEG screenshot (model side only). Returns the re-encoded JPEG and the badges.
public func stampSetOfMarkJpeg(
    _ jpeg: Data, _ origOrigin: PixelPoint, _ origSize: (width: Int, height: Int),
    _ candidates: [SomCandidate], _ jpegQuality: Int
) throws -> (jpeg: Data, badges: [SomCandidate]) {
    guard var pixmap = Pixmap.decode(jpeg) else { throw EvaError("Failed to decode screenshot for Set-of-Mark") }
    if origSize.width <= 0 || origSize.height <= 0 { return (jpeg, []) }
    for i in stride(from: 3, to: pixmap.data.count, by: 4) { pixmap.data[i] = 255 }
    let kept = stampSetOfMarkOnPixmap(&pixmap, origOrigin, origSize, candidates)
    return (try pixmap.jpegData(quality: jpegQuality), kept)
}

/// Click-through screen badges for "Show numbers".
public func candidatesToNumberAnnotations(_ candidates: [SomCandidate]) -> [AnnotationItem] {
    candidates.prefix(maxSomBadges).enumerated().map { i, c in
        .box(x: c.rect.left, y: c.rect.top, width: max(c.rect.right - c.rect.left, 16),
             height: max(c.rect.bottom - c.rect.top, 16), color: "#f59e0b", label: "#\(i + 1)", fillAlpha: 24)
    }
}

/// Stamps badges onto `shot` in place and returns them.
public func applySetOfMark(_ shot: inout ScreenshotResult, _ candidates: [SomCandidate], _ jpegQuality: Int) throws -> [SomCandidate] {
    if candidates.isEmpty || shot.origWidth <= 0 || shot.origHeight <= 0 { return [] }
    guard let raw = Data(base64Encoded: shot.base64Data) else {
        throw EvaError("Failed to decode base64 screenshot for Set-of-Mark")
    }
    let stamped = try stampSetOfMarkJpeg(raw, PixelPoint(shot.origLeft, shot.origTop),
                                         (shot.origWidth, shot.origHeight), candidates, jpegQuality)
    if !stamped.badges.isEmpty {
        shot.sizeBytes = stamped.jpeg.count
        shot.base64Data = stamped.jpeg.base64EncodedString()
    }
    return stamped.badges
}

/// A compact one-line legend (`#1=e1 "Play", #2=e2 "Share"`) for model prompts.
public func formatSomLegend(_ badges: [SomCandidate]) -> String {
    if badges.isEmpty { return "" }
    let items = badges.map { b in
        let clean = b.name.scalarPrefix(24)
        return clean.isEmpty ? "#\(b.index)=\(b.elementId)(\(b.role))" : "#\(b.index)=\(b.elementId) \"\(clean)\""
    }
    return "SET-OF-MARK BADGES: \(items.joined(separator: ", "))"
}
