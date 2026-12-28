import CoreGraphics
import EvaCore
import Foundation
import Testing
@testable import EvaApp

@Suite struct TakeoverWiringTests {
    @Test func theShortcutIsRecognisedWhateverElseIsHeld() throws {
        let open = try Hotkey.parse("Alt+Shift+Space")
        let space: Int64 = 49
        #expect(matches(open, keyCode: space, flags: [.maskAlternate, .maskShift]))
        // Caps lock and the like are not part of a shortcut.
        #expect(matches(open, keyCode: space, flags: [.maskAlternate, .maskShift, .maskAlphaShift, .maskNonCoalesced]))
        #expect(!matches(open, keyCode: space, flags: [.maskAlternate]))
        #expect(!matches(open, keyCode: space, flags: [.maskAlternate, .maskShift, .maskCommand]))
        #expect(!matches(open, keyCode: 37, flags: [.maskAlternate, .maskShift]))
    }

    @Test func takeoverIsOffUnlessTheFileTurnsItOn() throws {
        #expect(!AppConfig().takeoverEnabled)
        var on = AppConfig()
        on.takeoverEnabled = true
        let saved = try JSONEncoder().encode(on)
        #expect(try JSONDecoder().decode(AppConfig.self, from: saved).takeoverEnabled)
        #expect(String(decoding: saved, as: UTF8.self).contains("\"takeover_enabled\":true"))
    }
}
