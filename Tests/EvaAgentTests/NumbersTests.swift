import EvaAccessibility
import EvaDesktop
import Testing
@testable import EvaAgent

@Suite struct NumbersTests {
    @Test func parsesDigitsWordsAndRejectsOutOfRangeNumbers() {
        #expect(parseNumberCommand("Show numbers.", overlayActive: false) == .show)
        #expect(parseNumberCommand("Hide the numbers", overlayActive: true) == .hide)
        #expect(parseNumberCommand("Click number 7", overlayActive: false) == .click(7))
        #expect(parseNumberCommand("Click number twenty-three", overlayActive: false) == .click(23))
        #expect(parseNumberCommand("Click seven", overlayActive: true) == .click(7))
        #expect(parseNumberCommand("Click #48", overlayActive: false) == .click(48))
        // Out of range (0 or >48) -> invalid, never guessed
        #expect(parseNumberCommand("Click number 0", overlayActive: true) == .invalid)
        #expect(parseNumberCommand("Click number 99", overlayActive: true) == .invalid)
        // Normal speech when inactive stays nil
        #expect(parseNumberCommand("Click Save", overlayActive: false) == nil)
    }

    @Test func storeResolvesActiveBadgesAndClearsCleanly() throws {
        let store = NumberOverlayStore()
        #expect(!store.isActive)
        store.set(55, [SomCandidate(
            index: 3, elementId: "e3", name: "Submit", role: "btn", rect: Rect(left: 10, top: 10, right: 80, bottom: 40))])
        #expect(store.isActive)
        let (hwnd, badge) = try #require(store.resolve(3))
        #expect(hwnd == 55)
        #expect(badge.elementId == "e3")
        #expect(store.resolve(4) == nil)
        store.clear()
        #expect(!store.isActive)
    }
}
