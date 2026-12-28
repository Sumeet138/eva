import Foundation
import Testing
@testable import EvaCore

/// Runs `body` with a fresh folder and removes it afterwards.
func withTempDir<T>(_ body: (URL) throws -> T) rethrows -> T {
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "eva-core-test-\(UUID().hyphenated)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: dir) }
    return try body(dir)
}

func roundTrip<T: Codable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(value.prettyJSON().utf8))
}

/// `value` as JSON without some keys, decoded again.
func reload<T: Codable>(_ value: T, without keys: String...) throws -> T {
    var fields = try #require(try JSONValue(encoding: value).objectValue)
    for key in keys { #expect(fields.removeValue(forKey: key) != nil, "\(key)") }
    return try JSONValue.object(fields).decode()
}
