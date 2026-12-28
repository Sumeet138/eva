import Foundation

/// The RFC 3339 form chrono writes: UTC, with 0, 3 or 6 fraction digits.
public enum Timestamp {
    /// `suffix` is `Z` in JSON and `+00:00` in Markdown exports.
    public static func string(_ date: Date, suffix: String = "Z") -> String {
        let p = parts(date)
        let fraction = p.micros == 0 ? ""
            : p.micros % 1000 == 0 ? "." + pad(p.micros / 1000, 3) : "." + pad(p.micros, 6)
        return "\(pad(p.year, 4))-\(pad(p.month, 2))-\(pad(p.day, 2))T\(clock(p))\(fraction)\(suffix)"
    }

    /// UTC time of day with milliseconds, for example `06:48:05.900`.
    public static func clockMillis(_ date: Date) -> String {
        let p = parts(date)
        return clock(p) + "." + pad(p.micros / 1000, 3)
    }

    /// Any RFC 3339 timestamp, with any offset and number of fraction digits.
    public static func parse(_ text: String) -> Date? {
        let pattern = #/(\d{4})-(\d{2})-(\d{2})[Tt ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(?:([Zz])|([+-])(\d{2}):(\d{2}))/#
        guard let m = text.wholeMatch(of: pattern)?.output,
              let year = Int(m.1), let month = Int(m.2), let day = Int(m.3),
              let hour = Int(m.4), let minute = Int(m.5), let second = Int(m.6),
              (1...12).contains(month), hour < 24, minute < 60, second <= 60 else { return nil }
        let days = daysFromCivil(year, month, day)
        guard day >= 1, civil(days) == (year, month, day) else { return nil }
        var offset = 0
        if let sign = m.9, let h = m.10.flatMap({ Int($0) }), let min = m.11.flatMap({ Int($0) }) {
            guard h < 24, min < 60 else { return nil }
            offset = (h * 3600 + min * 60) * (sign == "-" ? -1 : 1)
        }
        let whole = days * 86400 + hour * 3600 + minute * 60 + second - offset
        let fraction = m.7.flatMap { Double("0." + $0) } ?? 0
        return Date(timeIntervalSinceReferenceDate: Double(whole - referenceEpoch) + fraction)
    }

    private typealias Parts = (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, micros: Int)
    private static let referenceEpoch = Int(Date.timeIntervalBetween1970AndReferenceDate)

    private static func parts(_ date: Date) -> Parts {
        let t = date.timeIntervalSinceReferenceDate
        var seconds = Int(t.rounded(.down))
        var micros = Int(((t - t.rounded(.down)) * 1_000_000).rounded())
        if micros == 1_000_000 { seconds += 1; micros = 0 }
        seconds += referenceEpoch
        let days = Int((Double(seconds) / 86400).rounded(.down))
        let rest = seconds - days * 86400
        let (year, month, day) = civil(days)
        return (year, month, day, rest / 3600, rest / 60 % 60, rest % 60, micros)
    }

    private static func clock(_ p: Parts) -> String { "\(pad(p.hour, 2)):\(pad(p.minute, 2)):\(pad(p.second, 2))" }

    private static func pad(_ n: Int, _ width: Int) -> String {
        let s = String(n)
        return String(repeating: "0", count: max(0, width - s.count)) + s
    }

    // Gregorian calendar arithmetic on days since 1970-01-01.
    private static func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        return era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
    }

    private static func civil(_ days: Int) -> (Int, Int, Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, doy - (153 * mp + 2) / 5 + 1)
    }
}

extension KeyedDecodingContainer {
    func decodeTimestamp(_ key: Key) throws -> Date {
        guard let date = Timestamp.parse(try decode(String.self, forKey: key)) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "invalid timestamp")
        }
        return date
    }

    func decodeTimestampIfPresent(_ key: Key) throws -> Date? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeTimestamp(key)
    }
}
