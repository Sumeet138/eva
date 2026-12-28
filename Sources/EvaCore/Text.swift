import Foundation

/// String operations on Unicode scalars and bytes, shared by all modules.
///
/// Swift compares whole grapheme clusters: `"a\r\nb"` has no `"\n"` character, and a prefix followed by a
/// combining mark does not match. The matchers were tuned against byte and scalar comparisons, so use these.
extension StringProtocol where SubSequence == Substring {
    /// `to_ascii_lowercase`: other letters stay as they are.
    public func asciiLowercased() -> String {
        String(decoding: utf8.map { $0 >= 65 && $0 <= 90 ? $0 | 0x20 : $0 }, as: UTF8.self)
    }

    /// `eq_ignore_ascii_case`
    public func equalsIgnoringASCIICase(_ other: some StringProtocol) -> Bool {
        func low(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b | 0x20 : b }
        return utf8.elementsEqual(other.utf8) { low($0) == low($1) }
    }

    /// `trim`: Unicode white space at both ends.
    public func trimmed() -> String {
        String(trimmingScalars { $0.properties.isWhitespace })
    }

    /// `trim_matches`
    public func trimmingScalars(where drop: (Unicode.Scalar) -> Bool) -> Substring {
        trimmingScalarsStart(where: drop).trimmingScalarsEnd(where: drop)
    }

    /// `trim_start_matches`
    public func trimmingScalarsStart(where drop: (Unicode.Scalar) -> Bool) -> Substring {
        let u = unicodeScalars
        var start = u.startIndex
        while start < u.endIndex, drop(u[start]) { u.formIndex(after: &start) }
        return self[start...]
    }

    /// `trim_end_matches`
    public func trimmingScalarsEnd(where drop: (Unicode.Scalar) -> Bool) -> Substring {
        let u = unicodeScalars
        var end = u.endIndex
        while end > u.startIndex {
            let before = u.index(before: end)
            guard drop(u[before]) else { break }
            end = before
        }
        return self[..<end]
    }

    /// `split_whitespace`
    public func splitWhitespace() -> [String] {
        String(self).unicodeScalars.split { $0.properties.isWhitespace }.map { String($0) }
    }

    /// `lines`: splits at `\n`, drops one trailing `\r`, and has no empty line after a final newline.
    public func textLines() -> [String] {
        var parts = String(self).utf8.split(separator: 10, omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts.map { part in
            String(decoding: part.last == 13 ? part.dropLast() : part, as: UTF8.self)
        }
    }

    /// `chars().count()`
    public var scalarCount: Int { unicodeScalars.count }

    /// `chars().take(n)`
    public func scalarPrefix(_ n: Int) -> String { String(String.UnicodeScalarView(unicodeScalars.prefix(n))) }

    /// The last `n` scalars.
    public func scalarSuffix(_ n: Int) -> String { String(String.UnicodeScalarView(unicodeScalars.suffix(n))) }

    /// `starts_with`, byte for byte.
    public func startsWith(_ prefix: String) -> Bool { utf8.starts(with: prefix.utf8) }

    /// `ends_with`, byte for byte.
    public func endsWith(_ suffix: String) -> Bool {
        utf8.count >= suffix.utf8.count && utf8.suffix(suffix.utf8.count).elementsEqual(suffix.utf8)
    }

    /// `strip_prefix`
    public func strippingPrefix(_ prefix: String) -> Substring? {
        startsWith(prefix) ? self[utf8.index(startIndex, offsetBy: prefix.utf8.count)...] : nil
    }

    /// `strip_suffix`
    public func strippingSuffix(_ suffix: String) -> Substring? {
        endsWith(suffix) ? self[..<utf8.index(endIndex, offsetBy: -suffix.utf8.count)] : nil
    }

    /// `contains`, byte for byte.
    public func containsText(_ needle: String) -> Bool {
        byteOffset(of: needle) != nil
    }

    /// `split_once`
    public func splitOnce(_ separator: String) -> (Substring, Substring)? {
        guard let at = byteOffset(of: separator) else { return nil }
        let start = utf8.index(startIndex, offsetBy: at)
        return (self[..<start], self[utf8.index(start, offsetBy: separator.utf8.count)...])
    }

    /// `replace`, byte for byte.
    public func replacingText(_ needle: String, with replacement: String) -> String {
        guard !needle.isEmpty else { return String(self) }
        var out = ""
        var rest = self[...]
        while let (before, after) = rest.splitOnce(needle) {
            out += before
            out += replacement
            rest = after
        }
        return out + rest
    }

    private func byteOffset(of needle: String) -> Int? {
        if needle.isEmpty { return 0 }
        func find(_ hay: UnsafeBufferPointer<UInt8>) -> Int? {
            var needle = needle
            return needle.withUTF8 { n in
                guard let base = hay.baseAddress, hay.count >= n.count,
                      let hit = memmem(base, hay.count, n.baseAddress!, n.count) else { return nil }
                return UnsafeRawPointer(hit) - UnsafeRawPointer(base)
            }
        }
        if let found = utf8.withContiguousStorageIfAvailable(find) { return found }
        return Array(utf8).withUnsafeBufferPointer(find)
    }
}

extension Unicode.Scalar {
    /// `char::is_alphanumeric`
    public var isAlphanumeric: Bool {
        if properties.isAlphabetic { return true }
        switch properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
}

/// An error that carries only a message for the user.
public struct EvaError: Error, LocalizedError, CustomStringConvertible, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}
