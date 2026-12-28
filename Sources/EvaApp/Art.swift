// The welcome artwork, rendered once and cached. Only the reveal and layout animate.
import AppKit
import CoreGraphics
import EvaDesktop
import SwiftUI

private func topLeftContext(_ width: Int, _ height: Int) -> CGContext? {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    return context
}

private func color(_ r: Int, _ g: Int, _ b: Int, _ a: Int) -> CGColor {
    CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: CGFloat(a) / 255)
}

/// Eva's head for the menu bar. The bundled app keeps `menubar.png` in its resources. A build run
/// from the source tree finds it in `Assets`.
func menuBarMark() -> CGImage? {
    var candidates: [URL] = []
    if let resources = Bundle.main.resourceURL { candidates.append(resources.appendingPathComponent("menubar.png")) }
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<3 { root.deleteLastPathComponent() }
    candidates.append(root.appendingPathComponent("Assets/menubar.png"))
    for url in candidates {
        if let data = try? Data(contentsOf: url), let provider = CGDataProvider(data: data as CFData),
           let image = CGImage(pngDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            return image
        }
    }
    return nil
}

enum EvaArtwork {
    static let ribbon: CGImage? = drawRibbon()
    static let letters: CGImage? = drawLetters()

    private static func drawRibbon() -> CGImage? {
        guard let context = topLeftContext(1400, 400), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        for i in 0..<56 {
            let u = CGFloat(i) / 55
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: 220))
            path.addCurve(to: CGPoint(x: 667, y: 224 - 45 * u),
                          control1: CGPoint(x: 280, y: 130 + 175 * u), control2: CGPoint(x: 415, y: 490 - 510 * u))
            path.addCurve(to: CGPoint(x: 1400, y: 182),
                          control1: CGPoint(x: 970, y: -105 + 478 * u), control2: CGPoint(x: 1050, y: 337 - 144 * u))
            let alpha = Int(35 + 132 * pow(sin(u * .pi), 3))
            let stops: [(CGFloat, Int, Int, Int, Int)] = [
                (0, 201, 127, 253, 0), (0.23, 169, 115, 251, alpha), (0.44, 255, 157, 197, alpha),
                (0.54, 255, 205, 146, alpha), (0.68, 241, 140, 193, alpha), (0.83, 120, 231, 206, alpha),
                (1, 120, 234, 212, 0),
            ]
            guard let gradient = CGGradient(
                colorsSpace: space, colors: stops.map { color($0.1, $0.2, $0.3, $0.4) } as CFArray,
                locations: stops.map(\.0))
            else { return nil }
            context.saveGState()
            context.addPath(path)
            context.setLineWidth(1.35)
            context.replacePathWithStrokedPath()
            context.clip()
            context.drawLinearGradient(
                gradient, start: .zero, end: CGPoint(x: 1400, y: 0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            context.restoreGState()
        }
        // Place the supplied cursor on a soft dark core in the ribbon.
        context.setFillColor(color(10, 10, 11, 20))
        for radius in stride(from: 164, through: 35, by: -3) {
            let r = CGFloat(radius)
            context.fillEllipse(in: CGRect(x: 700 - r, y: 200 - r, width: r * 2, height: r * 2))
        }
        if let mark = menuBarMark() {
            context.saveGState()
            context.translateBy(x: 640, y: 132)
            context.scaleBy(x: 1.6, y: 1.6)
            context.translateBy(x: 0, y: CGFloat(mark.height))
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .high
            context.draw(mark, in: CGRect(x: 0, y: 0, width: mark.width, height: mark.height))
            context.restoreGState()
        }
        return context.makeImage()
    }

    private static func drawLetters() -> CGImage? {
        guard let context = topLeftContext(960, 192) else { return nil }
        if let face = Typography.inter(false) {
            let word = "Welcome to"
            let size: CGFloat = 129
            let width = Typography.measureText(word, size, face)
            Typography.drawText(
                in: context, face, word, size, ((960 - width) / 2).rounded(.towardZero), 134, color(246, 243, 249, 255))
        }
        return context.makeImage()
    }
}

/// Light and signature.
public enum EvaArt {
    @MainActor
    public static func light(width: CGFloat, reveal: CGFloat) -> some View {
        Group {
            if let image = EvaArtwork.ribbon {
                Image(decorative: image, scale: 1).resizable()
            } else {
                Color.clear
            }
        }
        .frame(width: width * (0.6 + 0.4 * reveal), height: width / 3.5)
        .opacity(Double(reveal))
    }

    /// `t` from 0 to 1 writes the words in from the left.
    @MainActor
    public static func signature(_ t: CGFloat) -> some View {
        Group {
            if let image = EvaArtwork.letters {
                Image(decorative: image, scale: 1).resizable()
            } else {
                Color.clear
            }
        }
        .frame(width: 320, height: 64)
        .frame(width: max(320 * t, 0), height: 64, alignment: .leading)
        .clipped()
        .frame(width: 320, height: 64, alignment: .leading)
    }
}
