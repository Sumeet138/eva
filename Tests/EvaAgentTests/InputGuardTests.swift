import EvaAccessibility
import EvaCore
import EvaDesktop
import Foundation
import Testing
@testable import EvaAgent

/// Records every input call instead of sending it.
final class FakeInput: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    private let popup: ConfirmShield.Popup?
    private let focused: Bool

    /// `popup` is the open confirmation popup, `focused` whether it has the keyboard.
    init(popup: ConfirmShield.Popup? = nil, focused: Bool = false) {
        self.popup = popup
        self.focused = focused
    }

    var sent: [String] { lock.withLock { calls } }

    private func log(_ call: String) { lock.withLock { calls.append(call) } }

    var guarded: GuardedInput {
        var raw = RawInput()
        raw.click = { [self] window, x, y, _, _ in log("click \(window) \(x),\(y)") }
        raw.hover = { [self] in log("hover \($0) \($1),\($2)") }
        raw.scroll = { [self] in log("scroll \($0) \($1.x),\($1.y) \($2) \($3)") }
        raw.drag = { [self] window, from, to, _, _, _ in log("drag \(window) \(from.x),\(from.y) \(to.x),\(to.y)") }
        raw.dragDrop = { [self] window, from, _, to, _ in log("drop \(window) \(from.x),\(from.y) \(to.x),\(to.y)") }
        raw.draw = { [self] window, strokes, _, _, _, _ in
            log("draw \(window)")
            return strokes.count
        }
        raw.move = { [self] window, dx, dy, _, _, _ in log("move \(window) \(dx),\(dy)") }
        raw.hold = { [self] window, keys, ms, _ in
            log("hold \(window) \(keys)")
            return ms
        }
        raw.hotkey = { [self] in log("hotkey \($0)") }
        raw.type = { [self] in log("type \($0)") }
        raw.window = { [self] in log("window \($0) \($1)") }
        raw.batch = { try $0() }
        raw.releaseAll = {}
        raw.pointer = { PixelPoint(0, 0) }
        return GuardedInput(
            raw: raw, shield: ConfirmShield(popup: { [popup] in popup }, hasFocus: { [focused] _ in focused }))
    }
}

@Suite struct InputGuardTests {
    let popup = ConfirmShield.Popup(hwnd: 9, rect: Rect(left: 100, top: 100, right: 200, bottom: 200))

    private func message(_ body: () throws -> Void) -> String? {
        do { try body() } catch { return "\(error)" }
        return nil
    }

    private func shield(_ popup: ConfirmShield.Popup?, focused: Bool = false) -> ConfirmShield {
        ConfirmShield(popup: { popup }, hasFocus: { _ in focused })
    }

    @Test func allowsEverythingWithoutAPopup() throws {
        try shield(nil, focused: true).check(windows: [9, 0], points: [PixelPoint(150, 150)], keyboard: true)
    }

    @Test func refusesPointsOnThePopupAndAllowsPointsBesideIt() {
        let shield = shield(popup)
        for p in [PixelPoint(150, 150), PixelPoint(100, 100), PixelPoint(200, 200)] {
            #expect(message { try shield.check(points: [PixelPoint(1, 1), p]) }?.containsText("is on Eva's active Confirm dialog") == true)
        }
        #expect(message { try shield.check(windows: [1], points: [PixelPoint(99, 150), PixelPoint(150, 201)]) } == nil)
    }

    @Test func refusesThePopupAsTargetAndKeysOnlyWhileItHasTheKeyboard() {
        #expect(message { try shield(popup).check(windows: [1, 9]) }?.containsText("cannot target Eva's active Confirm dialog") == true)
        #expect(message { try shield(popup).check(keyboard: true) } == nil)
        #expect(message { try shield(popup, focused: true).check(keyboard: true) }?.containsText("awaiting human approval") == true)
        #expect(message { try shield(popup, focused: true).check(points: [PixelPoint(1, 1)]) } == nil)
    }

    @Test func refusesAllPointerInputWhenThePopupPositionIsUnknown() {
        let shield = shield(.init(hwnd: 9, rect: nil))
        #expect(message { try shield.check(points: [PixelPoint(1, 1)]) }?.containsText("position is unknown") == true)
        #expect(message { try shield.check(keyboard: true) } == nil)
    }

    @Test func aRefusedHoverIsNotSwallowed() {
        let fake = FakeInput(popup: popup)
        #expect(message { try fake.guarded.tryHover(1, PixelPoint(150, 150)) } != nil)
        #expect(message { try fake.guarded.tryClick(1, PixelPoint(150, 150)) } != nil)
        #expect(fake.sent.isEmpty)
    }

    @Test func typingStopsWhenThePopupTakesTheKeyboard() {
        let fake = FakeInput()
        var input = fake.guarded
        input.shield = ConfirmShield(popup: { [popup] in popup }, hasFocus: { _ in fake.sent.count >= 2 })
        #expect(message { try input.type(String(repeating: "a", count: 100)) }?.containsText("awaiting human approval") == true)
        #expect(fake.sent.count == 2)
    }

    @Test func typingKeepsEveryCharacterInOrder() throws {
        let fake = FakeInput(), text = "Привет 👩‍👩‍👧 naïve\r\nline two\tend, and some more text"
        try fake.guarded.type(text)
        #expect(fake.sent.map { String($0.unicodeScalars.dropFirst(5)) }.joined() == text)
    }
}
