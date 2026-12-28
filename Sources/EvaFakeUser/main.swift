// Stands in for a person at the keyboard and mouse, so takeover and stop tests can run unattended.
// Its events come from another process and carry no Eva stamp, which is how a person's input looks.
// It moves the real pointer and presses real keys: run it only in a benchmark.
//
// Usage: EvaFakeUser [--after-ms <n>] move <dx> <dy> [--steps <n>]
//                                     click <x> <y>
//                                     key <keycode>
//                                     esc2 [--gap-ms <n>]
import ApplicationServices
import Foundation

private var words = Array(CommandLine.arguments.dropFirst())

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

/// Removes `--name <value>` from the arguments and returns the value.
private func option(_ name: String) -> Int? {
    guard let at = words.firstIndex(of: name), at + 1 < words.count, let value = Int(words[at + 1]) else { return nil }
    words.removeSubrange(at...at + 1)
    return value
}

private func sleepMs(_ ms: Int) { Thread.sleep(forTimeInterval: Double(ms) / 1000) }

/// Prints when each input was sent, so a benchmark can time Eva's reaction from it.
private func sent(_ what: String) {
    print("{\"t\":\(Date().timeIntervalSince1970),\"sent\":\"\(what)\"}")
    fflush(stdout)
}

private let source = CGEventSource(stateID: .hidSystemState)

private func mouse(_ kind: CGEventType, _ at: CGPoint) {
    CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: at, mouseButton: .left)?
        .post(tap: .cghidEventTap)
}

private func key(_ code: CGKeyCode) {
    CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)?.post(tap: .cghidEventTap)
    sleepMs(40)
    CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
}

private func number(_ at: Int) -> Int {
    guard at < words.count, let value = Int(words[at]) else { fail("Expected a number as argument \(at)") }
    return value
}

guard AXIsProcessTrusted() else {
    fail("Accessibility is off for this program or its terminal, so macOS would drop the input.")
}

let delay = option("--after-ms") ?? 0
let steps = max(option("--steps") ?? 10, 1)
let gap = option("--gap-ms") ?? 250
guard let command = words.first else { fail("Commands: move, click, key, esc2") }
sleepMs(delay)

switch command {
case "move":
    let (dx, dy) = (number(1), number(2))
    let start = CGEvent(source: nil)?.location ?? .zero
    for step in 1...steps {
        let part = Double(step) / Double(steps)
        mouse(.mouseMoved, CGPoint(x: start.x + Double(dx) * part, y: start.y + Double(dy) * part))
        if step == 1 { sent("move") }
        sleepMs(8)
    }
case "click":
    let at = CGPoint(x: number(1), y: number(2))
    mouse(.mouseMoved, at)
    sleepMs(20)
    mouse(.leftMouseDown, at)
    sent("click")
    sleepMs(30)
    mouse(.leftMouseUp, at)
case "key":
    sent("key")
    key(CGKeyCode(number(1)))
case "esc2":
    sent("esc1")
    key(53)
    sleepMs(gap)
    sent("esc2")
    key(53)
default:
    fail("Unknown command '\(command)'. Commands: move, click, key, esc2")
}
