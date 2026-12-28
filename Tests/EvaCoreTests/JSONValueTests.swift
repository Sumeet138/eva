import Foundation
import Testing
@testable import EvaCore

/// JSON values and string functions.
@Suite struct JSONValueTests {
    @Test func printsLikeSerde() throws {
        let text = #"{"b":[1,-2,2.5,18446744073709551615,true,null],"a":"q\"\\/\n\u0001é"}"#
        let value = try JSONValue(parsing: text)
        #expect(value.jsonString == #"{"a":"q\"\\/\n\u0001é","b":[1,-2,2.5,18446744073709551615,true,null]}"#)
        #expect(value["b"]?[0]?.intValue == 1)
        #expect(value["b"]?[4]?.boolValue == true && value["b"]?[4]?.intValue == nil)
        #expect(value["b"]?[2]?.intValue == nil && value["b"]?[0]?.doubleValue == 1)
        #expect(try JSONValue(parsing: value.prettyString) == value)
        #expect(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) == value)
        #expect(JSONValue.array([]).prettyString == "[]")
        #expect(throws: (any Error).self) { try JSONValue(parsing: "{oops") }
    }

    @Test func textUsesScalarsNotGraphemes() {
        #expect("a\r\nb\n".textLines() == ["a", "b"])
        #expect("\n\n".textLines() == ["", ""])
        #expect("".textLines().isEmpty)
        #expect("a\r\nb".containsText("\n"))
        #expect("ÀB".asciiLowercased() == "Àb")
        #expect("e\u{301}x".strippingPrefix("e") != nil)
        #expect("a--b".replacingText("-", with: "") == "ab")
        #expect("k: v: w".splitOnce(": ").map { [$0.0, $0.1] } == ["k", "v: w"])
        #expect("\u{a0} hi \n".trimmed() == "hi")
        #expect("héllo".scalarPrefix(2) == "hé" && "héllo".scalarSuffix(3) == "llo")
    }
}
