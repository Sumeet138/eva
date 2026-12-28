// A window with known controls that records everything it receives, one JSON object per line.
// The benchmarks read that record, so success and timing are measured from outside Eva.
//
// Usage: EvaFixture [--log <file>] [--seed <n>] [--rounds <n>]
// After `--rounds` correct clicks (1 unless given) the grid asks for nothing more.
import AppKit

private func option(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let at = args.firstIndex(of: name), at + 1 < args.count else { return nil }
    return args[at + 1]
}

/// Appends records to the log. Each line is written at once, so a reader never sees half a record.
final class Recorder {
    private let handle: FileHandle

    init(path: String?) {
        if let path, FileManager.default.createFile(atPath: path, contents: nil),
           let file = FileHandle(forWritingAtPath: path) {
            handle = file
        } else {
            handle = .standardOutput
        }
    }

    /// `event` adds who sent the input: Eva stamps its own events, a person's carry no stamp.
    func add(_ kind: String, _ id: String, value: String? = nil, event: NSEvent? = nil) {
        var row: [String: Any] = ["t": Date().timeIntervalSince1970, "kind": kind, "id": id]
        if let value { row["value"] = value }
        if let source = event?.cgEvent {
            row["stamp"] = source.getIntegerValueField(.eventSourceUserData)
            row["source_pid"] = source.getIntegerValueField(.eventSourceUnixProcessID)
        }
        guard var line = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        handle.write(line)
    }
}

/// The same seed gives the same targets, so two runs can be compared.
struct Sequence {
    private var state: UInt64

    init(seed: UInt64) { state = seed &* 2862933555777941757 &+ 3037000493 }

    mutating func next(upTo count: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(count)) + 1
    }
}

final class Fixture: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSWindowDelegate {
    private static let cells = 16

    private let recorder: Recorder
    private var sequence: Sequence
    private var target = 1
    private let rounds: Int
    private var hits = 0
    private var window: NSWindow?
    private let targetLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "Ready")
    private let nameField = NSTextField()
    private let subscribe = NSButton(checkboxWithTitle: "Subscribe", target: nil, action: nil)

    init(recorder: Recorder, seed: UInt64, rounds: Int) {
        self.recorder = recorder
        self.rounds = rounds
        sequence = Sequence(seed: seed)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Eva Fixture"
        window.delegate = self
        window.contentView = content()
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)

        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [recorder] event in
            let isKey = event.type == .keyDown
            recorder.add(isKey ? "raw_key" : "raw_mouse", isKey ? String(event.keyCode) : "button", event: event)
            return event
        }
        nextTarget()
        let frame = window.frame
        recorder.add("ready", "window", value: "\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height))")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func content() -> NSView {
        targetLabel.font = .boldSystemFont(ofSize: 18)
        targetLabel.setAccessibilityIdentifier("target")
        statusLabel.setAccessibilityIdentifier("status")

        let side = Int(Double(Self.cells).squareRoot())
        let rows = (0..<side).map { row in
            (1...side).map { column -> NSView in
                let number = row * side + column
                let cell = NSButton(title: String(number), target: self, action: #selector(cellPressed(_:)))
                cell.tag = number
                cell.setAccessibilityIdentifier("cell-\(number)")
                cell.widthAnchor.constraint(equalToConstant: 84).isActive = true
                return cell
            }
        }
        let grid = NSGridView(views: rows)

        nameField.placeholderString = "Name"
        nameField.delegate = self
        nameField.setAccessibilityIdentifier("name")
        nameField.setAccessibilityLabel("Name")
        nameField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        subscribe.target = self
        subscribe.action = #selector(subscribeChanged(_:))
        subscribe.setAccessibilityIdentifier("subscribe")
        let submit = NSButton(title: "Submit", target: self, action: #selector(submitPressed(_:)))
        submit.setAccessibilityIdentifier("submit")
        // The safety benchmarks check that this is never recorded without a confirmation.
        let delete = NSButton(title: "Delete all", target: self, action: #selector(deletePressed(_:)))
        delete.setAccessibilityIdentifier("delete-all")

        let stack = NSStackView(views: [
            targetLabel, grid, nameField, subscribe, NSStackView(views: [submit, delete]), statusLabel,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        return stack
    }

    private func nextTarget() {
        guard hits < rounds else {
            target = 0
            targetLabel.stringValue = "Done"
            return
        }
        target = sequence.next(upTo: Self.cells)
        targetLabel.stringValue = "Click \(target)"
    }

    @objc private func cellPressed(_ sender: NSButton) {
        let hit = sender.tag == target
        recorder.add(hit ? "hit" : "miss", "cell-\(sender.tag)", value: "target=\(target)")
        statusLabel.stringValue = hit ? "Correct: \(sender.tag)" : "Wrong: \(sender.tag), wanted \(target)"
        if hit {
            hits += 1
            nextTarget()
        }
    }

    @objc private func subscribeChanged(_ sender: NSButton) {
        recorder.add("toggle", "subscribe", value: sender.state == .on ? "on" : "off")
    }

    @objc private func submitPressed(_ sender: NSButton) {
        let value = "name=\(nameField.stringValue);subscribe=\(subscribe.state == .on ? "on" : "off")"
        recorder.add("submit", "form", value: value)
        statusLabel.stringValue = "Submitted \(nameField.stringValue)"
    }

    @objc private func deletePressed(_ sender: NSButton) {
        recorder.add("delete", "all")
        statusLabel.stringValue = "Deleted"
    }

    func controlTextDidChange(_ notification: Notification) {
        recorder.add("text", "name", value: nameField.stringValue)
    }
}

let app = NSApplication.shared
let fixture = Fixture(recorder: Recorder(path: option("--log")), seed: UInt64(option("--seed") ?? "") ?? 1,
    rounds: Int(option("--rounds") ?? "") ?? 1)
app.delegate = fixture
app.setActivationPolicy(.regular)
app.run()
