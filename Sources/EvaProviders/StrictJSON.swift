import EvaCore

/// A strict JSON parser.
///
/// Whether model output parses decides what runs next, and `JSONSerialization` also takes trailing
/// commas and byte order marks, and keeps the first of two equal keys instead of the last.
struct StrictJSON {
    struct Invalid: Error {}

    private let bytes: [UInt8]
    private var pos = 0

    private init(_ bytes: [UInt8]) { self.bytes = bytes }

    /// The whole text must be one value. `nil` when it is not valid JSON.
    static func parse(_ text: some StringProtocol) -> JSONValue? { parse(Array(text.utf8)) }

    static func parse(_ bytes: [UInt8]) -> JSONValue? {
        var parser = StrictJSON(bytes)
        guard let value = try? parser.value(depth: 128) else { return nil }
        parser.skipSpace()
        // Not `? value : nil`, where `nil` would mean the JSON value `null`.
        guard parser.pos == bytes.count else { return nil }
        return value
    }

    /// The JSON string at the start of `text`. Anything may follow it.
    static func leadingString(_ text: some StringProtocol) -> String? {
        var parser = StrictJSON(Array(text.utf8))
        parser.skipSpace()
        guard parser.peek == UInt8(ascii: "\"") else { return nil }
        return try? parser.string()
    }

    private var peek: UInt8? { pos < bytes.count ? bytes[pos] : nil }

    private mutating func skipSpace() {
        while let b = peek, b == 32 || b == 9 || b == 10 || b == 13 { pos += 1 }
    }

    private mutating func take(_ b: UInt8) -> Bool {
        guard peek == b else { return false }
        pos += 1
        return true
    }

    private mutating func expect(_ word: StaticString) throws {
        for i in 0..<word.utf8CodeUnitCount {
            guard take(word.utf8Start[i]) else { throw Invalid() }
        }
    }

    private mutating func value(depth: Int) throws -> JSONValue {
        skipSpace()
        guard let b = peek else { throw Invalid() }
        switch b {
        case UInt8(ascii: "n"):
            try expect("null")
            return .null
        case UInt8(ascii: "t"):
            try expect("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try expect("false")
            return .bool(false)
        case UInt8(ascii: "\""):
            return .string(try string())
        case UInt8(ascii: "["):
            guard depth > 1 else { throw Invalid() }
            pos += 1
            var items: [JSONValue] = []
            skipSpace()
            if take(UInt8(ascii: "]")) { return .array(items) }
            while true {
                items.append(try value(depth: depth - 1))
                skipSpace()
                if take(UInt8(ascii: "]")) { return .array(items) }
                guard take(UInt8(ascii: ",")) else { throw Invalid() }
            }
        case UInt8(ascii: "{"):
            guard depth > 1 else { throw Invalid() }
            pos += 1
            var fields: [String: JSONValue] = [:]
            skipSpace()
            if take(UInt8(ascii: "}")) { return .object(fields) }
            while true {
                skipSpace()
                guard peek == UInt8(ascii: "\"") else { throw Invalid() }
                let key = try string()
                skipSpace()
                guard take(UInt8(ascii: ":")) else { throw Invalid() }
                fields.updateValue(try value(depth: depth - 1), forKey: key)
                skipSpace()
                if take(UInt8(ascii: "}")) { return .object(fields) }
                guard take(UInt8(ascii: ",")) else { throw Invalid() }
            }
        default:
            return try number()
        }
    }

    private mutating func string() throws -> String {
        pos += 1 // opening quote
        var out: [UInt8] = []
        var run = pos
        while let b = peek {
            if b == UInt8(ascii: "\"") {
                out += bytes[run..<pos]
                pos += 1
                return String(decoding: out, as: UTF8.self)
            }
            guard b >= 0x20 else { throw Invalid() }
            guard b == UInt8(ascii: "\\") else {
                pos += 1
                continue
            }
            out += bytes[run..<pos]
            pos += 1
            try escape(into: &out)
            run = pos
        }
        throw Invalid()
    }

    private mutating func escape(into out: inout [UInt8]) throws {
        guard let b = peek else { throw Invalid() }
        pos += 1
        switch b {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(b)
        case UInt8(ascii: "b"): out.append(8)
        case UInt8(ascii: "f"): out.append(12)
        case UInt8(ascii: "n"): out.append(10)
        case UInt8(ascii: "r"): out.append(13)
        case UInt8(ascii: "t"): out.append(9)
        case UInt8(ascii: "u"):
            var code = try hex4()
            if (0xD800..<0xDC00).contains(code) {
                try expect("\\u")
                let low = try hex4()
                guard (0xDC00..<0xE000).contains(low) else { throw Invalid() }
                code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00)
            }
            guard let scalar = Unicode.Scalar(code) else { throw Invalid() }
            out += Array(String(Character(scalar)).utf8)
        default: throw Invalid()
        }
    }

    private mutating func hex4() throws -> UInt32 {
        var code: UInt32 = 0
        for _ in 0..<4 {
            guard let b = peek, let digit = Character(Unicode.Scalar(b)).hexDigitValue else { throw Invalid() }
            code = code << 4 | UInt32(digit)
            pos += 1
        }
        return code
    }

    private mutating func digits() throws {
        let start = pos
        while let b = peek, b >= 48, b <= 57 { pos += 1 }
        guard pos > start else { throw Invalid() }
    }

    private mutating func number() throws -> JSONValue {
        let start = pos
        let negative = take(UInt8(ascii: "-"))
        if !take(UInt8(ascii: "0")) {
            try digits()
        } else if let b = peek, b >= 48, b <= 57 {
            throw Invalid()
        }
        var whole = true
        if take(UInt8(ascii: ".")) {
            whole = false
            try digits()
        }
        if take(UInt8(ascii: "e")) || take(UInt8(ascii: "E")) {
            whole = false
            if !take(UInt8(ascii: "+")) { _ = take(UInt8(ascii: "-")) }
            try digits()
        }
        let text = String(decoding: bytes[start..<pos], as: UTF8.self)
        if whole, text != "-0" {
            if let i = Int64(text) { return .int(i) }
            if !negative, let u = UInt64(text) { return .uint(u) }
        }
        guard let d = Double(text), d.isFinite else { throw Invalid() }
        return .double(d)
    }
}

extension JSONValue {
    /// `pointer`: follows object keys and array positions.
    func at(_ path: String...) -> JSONValue? {
        var value = self
        for key in path {
            let next = value[key] ?? Int(key).flatMap { value[$0] }
            guard let next else { return nil }
            value = next
        }
        return value
    }
}
