import AppKit
import EvaCore

public enum ClipboardContent: Equatable, Sendable {
    case text(String)
    case image(width: Int, height: Int)
    case empty
}

private func clipboardImageSize() -> (Int, Int)? {
    let pasteboard = NSPasteboard.general
    guard let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff),
          let image = NSBitmapImageRep(data: data)
    else { return nil }
    return (image.pixelsWide, image.pixelsHigh)
}

/// Whether the clipboard holds something that its app marked as secret, as password managers do, or that comes from
/// an app in `excluded`. See nspasteboard.org for the markers.
public func isPrivateClipboard(types: [String], source: String?, excluded: [String]) -> Bool {
    types.contains { ["org.nspasteboard.ConcealedType", "com.agilebits.onepassword"].contains($0) }
        || source.map { isExcludedApp(excluded, processName: $0, windowTitle: "") } == true
}

public func clipboardIsPrivate(excluded: [String]) -> Bool {
    let pasteboard = NSPasteboard.general
    return isPrivateClipboard(
        types: pasteboard.types?.map(\.rawValue) ?? [],
        source: pasteboard.string(forType: NSPasteboard.PasteboardType("org.nspasteboard.source")), excluded: excluded)
}

/// The clipboard text (cut to `maxChars`), or whether it holds an image.
public func clipboardRead(_ maxChars: Int) -> ClipboardContent {
    if let text = NSPasteboard.general.string(forType: .string) {
        let cut = text.scalarPrefix(min(max(maxChars, 64), 32_000))
        if !cut.isEmpty { return .text(cut) }
    }
    if let (width, height) = clipboardImageSize() {
        return .image(width: width, height: height)
    }
    return .empty
}

public func clipboardWriteText(_ text: String) throws {
    NSPasteboard.general.clearContents()
    if !NSPasteboard.general.setString(text, forType: .string) {
        throw EvaError("failed to write text to the clipboard")
    }
}

/// Unpremultiplied RGBA8 to PNG, so the pasted image keeps its transparency.
private func pngFromRgba(_ width: Int, _ height: Int, _ rgba: [UInt8]) -> Data? {
    guard width > 0, height > 0,
          let provider = CGDataProvider(data: Data(rgba) as CFData),
          let image = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: sRGB, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { return nil }
    return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
}

/// Copies RGBA8 image bytes to the clipboard.
public func clipboardWriteImageRgba(_ width: Int, _ height: Int, _ rgba: [UInt8]) throws {
    let (pixels, overflowA) = width.multipliedReportingOverflow(by: height)
    let (expected, overflowB) = pixels.multipliedReportingOverflow(by: 4)
    if overflowA || overflowB || width < 0 || height < 0 {
        throw EvaError("clipboard image dimensions overflow: \(width)x\(height)")
    }
    if rgba.count != expected {
        throw EvaError("clipboard RGBA buffer size mismatch: got \(rgba.count), expected \(expected)")
    }
    guard let png = pngFromRgba(width, height, rgba) else { throw EvaError("failed to write image to the clipboard") }
    NSPasteboard.general.clearContents()
    if !NSPasteboard.general.setData(png, forType: .png) {
        throw EvaError("failed to write image to the clipboard")
    }
}

/// Decodes an image file (`Downloads/file.jpg` shorthand included) onto the clipboard.
public func clipboardWriteImageFile(_ rawPath: String) throws -> (path: String, width: Int, height: Int) {
    let path = resolveUserFilePath(rawPath)
    if !FileManager.default.fileExists(atPath: path) { throw EvaError("image file not found: \(path)") }
    guard let data = FileManager.default.contents(atPath: path),
          let image = NSBitmapImageRep(data: data),
          let png = image.representation(using: .png, properties: [:])
    else { throw EvaError("failed to decode image file \(path)") }
    NSPasteboard.general.clearContents()
    if !NSPasteboard.general.setData(png, forType: .png) {
        throw EvaError("failed to write image to the clipboard")
    }
    return (path, image.pixelsWide, image.pixelsHigh)
}

/// Puts files on the clipboard as Finder does, ready to paste. Returns the resolved paths.
public func clipboardWriteFiles(_ paths: [String]) throws -> [String] {
    var resolved: [String] = []
    for raw in paths {
        let path = resolveUserFilePath(raw)
        if !FileManager.default.fileExists(atPath: path) { throw EvaError("file not found for clipboard copy: \(path)") }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        resolved.append(realpath(path, &buffer).map { String(cString: $0) } ?? path)
    }
    if resolved.isEmpty { throw EvaError("clipboard_copy_files requires at least one file path") }
    NSPasteboard.general.clearContents()
    if !NSPasteboard.general.writeObjects(resolved.map { URL(fileURLWithPath: $0) as NSURL }) {
        throw EvaError("failed to copy files to the clipboard")
    }
    return resolved
}

func resolveUserFilePath(_ raw: String) -> String {
    let t = String(raw.trimmed().trimmingScalars { $0 == "\"" })
    if t.startsWith("/") { return t }
    let low = t.asciiLowercased()
    for (prefix, folder) in [
        ("downloads\\", "Downloads"), ("downloads/", "Downloads"),
        ("desktop\\", "Desktop"), ("desktop/", "Desktop"),
        ("documents\\", "Documents"), ("documents/", "Documents"),
    ] where low.startsWith(prefix) {
        return "\(homePath())/\(folder)/\(String(String.UnicodeScalarView(t.unicodeScalars.dropFirst(prefix.unicodeScalars.count))))"
    }
    return t
}
