import CoreGraphics
import EvaCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An in-memory premultiplied RGBA image, rows top-down. Used for screenshots and previews, never
/// for on-screen overlays, which draw straight into their view.
public struct Pixmap: Sendable {
    public let width: Int
    public let height: Int
    public var data: [UInt8]

    public init?(_ width: Int, _ height: Int) {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        self.width = width
        self.height = height
        data = [UInt8](repeating: 0, count: width * height * 4)
    }

    /// Runs `body` with a context whose origin is the top-left corner and y grows downwards.
    public mutating func draw(_ body: (CGContext) -> Void) {
        let (w, h) = (width, height)
        data.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: 1, y: -1)
            body(context)
        }
    }

    public func cgImage() -> CGImage? {
        guard let provider = CGDataProvider(data: Data(data) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: sRGB, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Decodes PNG, JPEG or any other image ImageIO reads.
    public static func decode(_ bytes: Data) -> Pixmap? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              var pixmap = Pixmap(image.width, image.height)
        else { return nil }
        let size = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        pixmap.draw { context in
            // Images draw upright in an unflipped context.
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: size)
        }
        return pixmap
    }

    func rgb(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let i = (y * width + x) * 4
        return (data[i], data[i + 1], data[i + 2])
    }

    /// Encodes as opaque JPEG; `quality` is 1...100.
    func jpegData(quality: Int) throws -> Data {
        guard let provider = CGDataProvider(data: Data(data) as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: sRGB, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw EvaError("failed to build RGB image buffer") }
        return try encode(image, .jpeg, [kCGImageDestinationLossyCompressionQuality: Double(quality) / 100])
    }

    func pngData() throws -> Data {
        guard let image = cgImage() else { throw EvaError("failed to build PNG buffer") }
        return try encode(image, .png, [:])
    }

    private func encode(_ image: CGImage, _ type: UTType, _ options: [CFString: Any]) throws -> Data {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else {
            throw EvaError("failed to create an image encoder")
        }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw EvaError("failed to encode image") }
        return out as Data
    }
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ r: Int, _ g: Int, _ b: Int, _ a: Int = 255) -> CGColor {
    CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: CGFloat(a) / 255)
}

/// The rounded rectangle shared by the overlay pill and annotations, with quadratic corners.
func roundedRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> CGPath {
    let r = min(radius, w * 0.5, h * 0.5)
    let path = CGMutablePath()
    path.move(to: CGPoint(x: x + r, y: y))
    path.addLine(to: CGPoint(x: x + w - r, y: y))
    path.addQuadCurve(to: CGPoint(x: x + w, y: y + r), control: CGPoint(x: x + w, y: y))
    path.addLine(to: CGPoint(x: x + w, y: y + h - r))
    path.addQuadCurve(to: CGPoint(x: x + w - r, y: y + h), control: CGPoint(x: x + w, y: y + h))
    path.addLine(to: CGPoint(x: x + r, y: y + h))
    path.addQuadCurve(to: CGPoint(x: x, y: y + h - r), control: CGPoint(x: x, y: y + h))
    path.addLine(to: CGPoint(x: x, y: y + r))
    path.addQuadCurve(to: CGPoint(x: x + r, y: y), control: CGPoint(x: x, y: y))
    path.closeSubpath()
    return path
}

extension CGContext {
    func fill(_ path: CGPath, _ color: CGColor) {
        setFillColor(color)
        addPath(path)
        fillPath()
    }

    func stroke(_ path: CGPath, _ color: CGColor, width: CGFloat, cap: CGLineCap = .butt, join: CGLineJoin = .miter) {
        setStrokeColor(color)
        setLineWidth(width)
        setLineCap(cap)
        setLineJoin(join)
        setMiterLimit(4)
        addPath(path)
        strokePath()
    }
}
