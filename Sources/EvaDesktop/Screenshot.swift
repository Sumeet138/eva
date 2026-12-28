import EvaAccessibility
import EvaCore
import Foundation

public enum ScreenResolution: String, Codable, Sendable, CaseIterable {
    /// 170x96 max — ultra-tiny instant layout check
    case p96
    /// 256x144 max — coarse scene and panel locator
    case p144
    /// 426x240 max — fast default visual fallback
    case p240
    /// 640x360 max — sharp buttons, menus, medium text
    case p360
    /// 854x480 max — detailed inspection
    case p480
    /// 1280x720 max — fine small text and dense icons
    case p720

    public static func fromStrLoose(_ s: String) -> ScreenResolution {
        let low = s.trimmed().asciiLowercased()
        let digits = String(String.UnicodeScalarView(low.unicodeScalars.filter { ("0"..."9").contains($0) }))
        if let h = UInt32(digits) {
            switch h {
            case 0...110: return .p96
            case 111...180: return .p144
            case 181...290: return .p240
            case 291...410: return .p360
            case 411...580: return .p480
            default: return .p720
            }
        }
        switch low {
        case "tiny", "micro", "lowest": return .p96
        case "low", "fast", "ultra_fast": return .p144
        case "small": return .p240
        case "medium", "med": return .p360
        case "hd", "high": return .p720
        default: return .p240
        }
    }

    public var maxDims: (width: Int, height: Int) {
        switch self {
        case .p96: return (170, 96)
        case .p144: return (256, 144)
        case .p240: return (426, 240)
        case .p360: return (640, 360)
        case .p480: return (854, 480)
        case .p720: return (1280, 720)
        }
    }

    public var jpegQuality: Int {
        switch self {
        case .p96: return 64
        case .p144: return 68
        case .p240: return 72
        case .p360: return 75
        case .p480: return 78
        case .p720: return 84
        }
    }

    public var label: String {
        switch self {
        case .p96: return "96p"
        case .p144: return "144p"
        case .p240: return "240p"
        case .p360: return "360p"
        case .p480: return "480p"
        case .p720: return "720p"
        }
    }
}

public enum ScreenshotScope: Codable, Equatable, Sendable {
    case screen
    case window
    case region(left: Int, top: Int, width: Int, height: Int)

    private enum Key: String, CodingKey { case region }
    private struct Region: Codable { var left, top, width, height: Int }

    public init(from decoder: Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            switch name {
            case "screen": self = .screen
            case "window": self = .window
            default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown variant `\(name)`"))
            }
            return
        }
        let r = try decoder.container(keyedBy: Key.self).decode(Region.self, forKey: .region)
        self = .region(left: r.left, top: r.top, width: r.width, height: r.height)
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .screen:
            var c = encoder.singleValueContainer()
            try c.encode("screen")
        case .window:
            var c = encoder.singleValueContainer()
            try c.encode("window")
        case let .region(left, top, width, height):
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(Region(left: left, top: top, width: width, height: height), forKey: .region)
        }
    }
}

public struct ScreenshotResult: Codable, Equatable, Sendable {
    public var mimeType: String
    public var base64Data: String
    public var resolution: String
    public var imgWidth: Int
    public var imgHeight: Int
    public var origLeft: Int
    public var origTop: Int
    public var origWidth: Int
    public var origHeight: Int
    public var sizeBytes: Int

    public init(
        mimeType: String, base64Data: String, resolution: String, imgWidth: Int, imgHeight: Int,
        origLeft: Int, origTop: Int, origWidth: Int, origHeight: Int, sizeBytes: Int
    ) {
        self.mimeType = mimeType
        self.base64Data = base64Data
        self.resolution = resolution
        self.imgWidth = imgWidth
        self.imgHeight = imgHeight
        self.origLeft = origLeft
        self.origTop = origTop
        self.origWidth = origWidth
        self.origHeight = origHeight
        self.sizeBytes = sizeBytes
    }

    private enum CodingKeys: String, CodingKey {
        case mimeType = "mime_type", base64Data = "base64_data", resolution
        case imgWidth = "img_width", imgHeight = "img_height"
        case origLeft = "orig_left", origTop = "orig_top", origWidth = "orig_width", origHeight = "orig_height"
        case sizeBytes = "size_bytes"
    }
}

public struct SnippetResult: Codable, Equatable, Sendable {
    public var screenshot: ScreenshotResult
    public var copiedToClipboard: Bool
    public var savedPath: String?

    private enum CodingKeys: String, CodingKey {
        case screenshot, copiedToClipboard = "copied_to_clipboard", savedPath = "saved_path"
    }

    public init(screenshot: ScreenshotResult, copiedToClipboard: Bool, savedPath: String?) {
        self.screenshot = screenshot
        self.copiedToClipboard = copiedToClipboard
        self.savedPath = savedPath
    }
}

public struct RawBgraFrame: Sendable {
    public var bgra: [UInt8]
    public var width: Int
    public var height: Int
    public var origLeft: Int
    public var origTop: Int
    public var origWidth: Int
    public var origHeight: Int

    public init(bgra: [UInt8], width: Int, height: Int, origLeft: Int, origTop: Int, origWidth: Int, origHeight: Int) {
        self.bgra = bgra
        self.width = width
        self.height = height
        self.origLeft = origLeft
        self.origTop = origTop
        self.origWidth = origWidth
        self.origHeight = origHeight
    }
}

func fitDimensions(_ origW: Int, _ origH: Int, _ maxW: Int, _ maxH: Int) -> (width: Int, height: Int) {
    if origW <= 0 || origH <= 0 { return (1, 1) }
    if origW <= maxW && origH <= maxH { return (origW, origH) }
    let scale = min(Double(maxW) / Double(origW), Double(maxH) / Double(origH))
    let w = min(max(Int((Double(origW) * scale).rounded()), 1), maxW)
    let h = min(max(Int((Double(origH) * scale).rounded()), 1), maxH)
    return (w, h)
}

private func resolveScopeBounds(_ scope: ScreenshotScope) -> (target: Int?, area: ScreenArea) {
    let front = foregroundHwnd()
    switch scope {
    case .window:
        if let front, let area = windowArea(front) { return (front, area) }
        return (nil, primaryScreen())
    case .screen:
        return (nil, front.flatMap(screenOf) ?? primaryScreen())
    case let .region(left, top, width, height):
        return (nil, ScreenArea(left: left, top: top, width: max(width, 1), height: max(height, 1)))
    }
}

private func checkArea(_ area: ScreenArea) throws {
    if area.width <= 0 || area.height <= 0 {
        throw EvaError("invalid capture dimensions \(area.width)x\(area.height)")
    }
}

/// Raw BGRA capture, with no JPEG or base64 encoding, for local vision.
public func captureRawBgraFrame(_ resolution: ScreenResolution, _ scope: ScreenshotScope) throws -> RawBgraFrame {
    let (target, area) = resolveScopeBounds(scope)
    try checkArea(area)
    let max = resolution.maxDims
    let out = fitDimensions(area.width, area.height, max.width, max.height)
    let bgra = try captureScaledBgra(target, area, out.width, out.height)
    return RawBgraFrame(bgra: bgra, width: out.width, height: out.height, origLeft: area.left,
                        origTop: area.top, origWidth: area.width, origHeight: area.height)
}

/// A JPEG screenshot from 96p to 720p, with optional cyan outlines around `annotateRects`.
public func captureScreenshot(
    _ resolution: ScreenResolution, _ scope: ScreenshotScope, _ annotateRects: [Rect] = []
) throws -> ScreenshotResult {
    try captureScreenshotWithSom(resolution, scope, annotateRects, []).screenshot
}

/// Screenshot with Set-of-Mark `#1..#48` badges stamped onto the raw frame before the one encode.
public func captureScreenshotWithSom(
    _ resolution: ScreenResolution, _ scope: ScreenshotScope, _ annotateRects: [Rect], _ somCandidates: [SomCandidate]
) throws -> (screenshot: ScreenshotResult, badges: [SomCandidate]) {
    let (target, area) = resolveScopeBounds(scope)
    try checkArea(area)
    let max = resolution.maxDims
    let out = fitDimensions(area.width, area.height, max.width, max.height)
    let bgra = try captureScaledBgra(target, area, out.width, out.height)
    return try encodeScreenshot(bgra, out.width, out.height, area, resolution, annotateRects, somCandidates)
}

private func opaquePixmap(_ bgra: [UInt8], _ w: Int, _ h: Int) throws -> Pixmap {
    guard var pixmap = Pixmap(w, h) else { throw EvaError("failed to allocate the screenshot buffer") }
    for i in stride(from: 0, to: min(bgra.count, pixmap.data.count) - 3, by: 4) {
        pixmap.data[i] = bgra[i + 2]
        pixmap.data[i + 1] = bgra[i + 1]
        pixmap.data[i + 2] = bgra[i]
        pixmap.data[i + 3] = 255
    }
    return pixmap
}

func encodeScreenshot(
    _ bgra: [UInt8], _ outW: Int, _ outH: Int, _ area: ScreenArea, _ resolution: ScreenResolution,
    _ annotateRects: [Rect], _ somCandidates: [SomCandidate]
) throws -> (screenshot: ScreenshotResult, badges: [SomCandidate]) {
    var pixmap = try opaquePixmap(bgra, outW, outH)
    let kept = somCandidates.isEmpty ? [] : stampSetOfMarkOnPixmap(
        &pixmap, PixelPoint(area.left, area.top), (area.width, area.height), somCandidates)

    // Optional lightweight cyan outlines directly in target coordinates.
    if !annotateRects.isEmpty {
        let sx = Double(outW) / Double(area.width)
        let sy = Double(outH) / Double(area.height)
        func put(_ x: Int, _ y: Int) {
            let i = (y * outW + x) * 4
            pixmap.data[i] = 0
            pixmap.data[i + 1] = 210
            pixmap.data[i + 2] = 255
        }
        func scaled(_ v: Int, _ scale: Double, _ limit: Int) -> Int {
            min(max(pixelInt(Double(v) * scale), 0), limit - 1)
        }
        for r in annotateRects.prefix(40) {
            let x0 = scaled(r.left - area.left, sx, outW), y0 = scaled(r.top - area.top, sy, outH)
            let x1 = scaled(r.right - area.left, sx, outW), y1 = scaled(r.bottom - area.top, sy, outH)
            if x1 > x0 + 1 && y1 > y0 + 1 {
                for x in x0...x1 {
                    put(x, y0)
                    put(x, y1)
                }
                for y in y0...y1 {
                    put(x0, y)
                    put(x1, y)
                }
            }
        }
    }

    let bytes = try pixmap.jpegData(quality: resolution.jpegQuality)
    let shot = ScreenshotResult(
        mimeType: "image/jpeg", base64Data: bytes.base64EncodedString(), resolution: resolution.label,
        imgWidth: outW, imgHeight: outH, origLeft: area.left, origTop: area.top,
        origWidth: area.width, origHeight: area.height, sizeBytes: bytes.count)
    return (shot, kept)
}

/// A region, window or screen snippet: a compact JPEG for the model, and optionally a crisp
/// copy (up to 1920x1080) on the clipboard and/or as a PNG file.
public func captureSnippet(
    _ resolution: ScreenResolution, _ scope: ScreenshotScope, _ copyToClipboard: Bool, _ savePath: String?
) throws -> SnippetResult {
    try captureSnippetSized(resolution, scope, copyToClipboard, savePath, 1920)
}

public func captureSnippetSized(
    _ resolution: ScreenResolution, _ scope: ScreenshotScope, _ copyToClipboard: Bool, _ savePath: String?, _ maxDim: Int
) throws -> SnippetResult {
    let screenshot = try captureScreenshot(resolution, scope)
    var copied = false
    var saved: String?

    if copyToClipboard || savePath != nil {
        let (target, area) = resolveScopeBounds(scope)
        let capW = min(max(maxDim, 200), 1920)
        let capH = min(max(capW * 9 / 16, capW * 3 / 4), 1080)
        let hi = fitDimensions(area.width, area.height, capW, max(capH, capW))
        let bgra = try captureScaledBgra(target, area, hi.width, hi.height)
        let pixmap = try opaquePixmap(bgra, hi.width, hi.height)

        if let raw = savePath?.trimmed(), !raw.isEmpty {
            let url: URL
            if raw.equalsIgnoringASCIICase("auto") {
                let dir = Paths.configRoot().appendingPathComponent("Eva-Computer/snippets")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                url = dir.appendingPathComponent("snippet-\(Int(Date().timeIntervalSince1970 * 1000)).png")
            } else {
                url = URL(fileURLWithPath: raw)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            do {
                try pixmap.pngData().write(to: url)
            } catch {
                throw EvaError("failed to save snippet PNG to \(url.path): \(error.localizedDescription)")
            }
            saved = url.path
        }

        if copyToClipboard {
            try clipboardWriteImageRgba(hi.width, hi.height, pixmap.data)
            copied = true
        }
    }

    return SnippetResult(screenshot: screenshot, copiedToClipboard: copied, savedPath: saved)
}

// MARK: - Canvas detection

extension ScreenshotResult {
    private func pixels() -> Pixmap? {
        Data(base64Encoded: base64Data).flatMap(Pixmap.decode)
    }

    /// Detects a blank paint canvas in an already captured preview: a near-solid white interior
    /// with non-white margins, so edits to an existing scene are never recentered.
    public func blankPaper() -> Rect? {
        guard let pixels = pixels() else { return nil }
        let w = pixels.width, h = pixels.height
        if w < 48 || h < 48 { return nil }
        func white(_ x: Int, _ y: Int) -> Bool {
            let p = pixels.rgb(x, y)
            return p.r >= 243 && p.g >= 243 && p.b >= 243
        }
        let (cx, cy) = (w / 2, h * 3 / 5)
        var l = cx, r = cx, t = cy, b = cy
        while l > 0 && white(l - 1, cy) { l -= 1 }
        while r + 1 < w && white(r + 1, cy) { r += 1 }
        while t > 0 && white(cx, t - 1) { t -= 1 }
        while b + 1 < h && white(cx, b + 1) { b += 1 }
        if r - l < w / 4 || b - t < h / 4 || t < h / 10 || l == 0 || r + 1 == w || b + 1 == h {
            return nil
        }
        // Ignore JPEG ringing on the edges and a small pointer over the page.
        let area = max(b - t - 6, 0) * max(r - l - 6, 0)
        var ink = 0
        for y in stride(from: t + 3, to: b - 3, by: 1) {
            for x in stride(from: l + 3, to: r - 3, by: 1) where !white(x, y) { ink += 1 }
        }
        if ink > area / 1000 { return nil }
        func sx(_ v: Int) -> Int { origLeft + v * origWidth / w }
        func sy(_ v: Int) -> Int { origTop + v * origHeight / h }
        return Rect(left: sx(l + 3), top: sy(t + 3), right: sx(r - 3), bottom: sy(b - 3))
    }

    /// The painted canvas inside a paint app (even when filled with art), found by scanning the
    /// interior that differs from the workspace backdrop.
    public func paintedCanvas() -> Rect? {
        if let blank = blankPaper() { return blank }
        guard let pixels = pixels() else { return nil }
        let w = pixels.width, h = pixels.height
        if w < 64 || h < 64 { return nil }
        let bg = pixels.rgb(w / 12, h * 3 / 5)
        func isBackground(_ x: Int, _ y: Int) -> Bool {
            let p = pixels.rgb(x, y)
            return abs(Int(p.r) - Int(bg.r)) <= 18 && abs(Int(p.g) - Int(bg.g)) <= 18 && abs(Int(p.b) - Int(bg.b)) <= 18
        }
        let yStart = h * 22 / 100, yEnd = h * 94 / 100
        let xStart = w * 6 / 100, xEnd = w * 95 / 100
        var minX = xEnd, maxX = xStart, minY = yEnd, maxY = yStart
        // Count non-background pixels per row and column so thin handles and scrollbars are ignored.
        for y in yStart..<yEnd {
            var count = 0
            for x in xStart..<xEnd where !isBackground(x, y) { count += 1 }
            if count > w / 5 {
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        if maxY <= minY + h / 5 { return nil }
        for x in xStart..<xEnd {
            var count = 0
            for y in minY...maxY where !isBackground(x, y) { count += 1 }
            if count > (maxY - minY) / 2 {
                minX = min(minX, x)
                maxX = max(maxX, x)
            }
        }
        if maxX <= minX + w / 5 { return nil }
        func sx(_ v: Int) -> Int { origLeft + v * origWidth / w }
        func sy(_ v: Int) -> Int { origTop + v * origHeight / h }
        return Rect(left: sx(minX + 2), top: sy(minY + 2), right: sx(max(maxX - 2, 0)), bottom: sy(max(maxY - 2, 0)))
    }
}
