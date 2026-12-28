// The last look before an action touches the desktop.
//
// The run loop judges what the user says and tells the permit of the running action. The action asks the permit
// right before every click, key and piece of text. Words that arrived a moment ago are not judged yet, so the action
// waits for the loop instead of going ahead on the old understanding.

import EvaAccessibility
import EvaCore
import EvaProviders
import Foundation

/// How long speech without new words may hold up actions.
let speechHoldLimit = Duration.seconds(4)

/// Tools that only read, navigate or draw Eva's own marks. The user loses nothing when the guess was wrong, so they
/// may run on an unfinished sentence and while the user speaks. Everything else waits.
private let harmlessTools: Set<String> = [
    "open_app", "open_url", "open_path", "switch_tab", "focus_window", "list_apps", "list_files", "list_windows",
    "read_file", "inspect", "wait", "watch_dom", "memory_read", "memory_search", "annotate_screen", "highlight",
    "clear_annotations", "show_numbers", "hide_numbers", "scroll", "clipboard_read", "done",
]

func isHarmless(_ tool: String, _ args: JSONValue) -> Bool {
    func flag(_ key: String, _ fallback: Bool) -> Bool { args[key]?.boolValue ?? fallback }
    switch tool {
    // The arguments come out of the unfinished sentence: "open calculator 25…".
    case "open_app": return (args["args"]?.stringValue ?? "").trimmed().isEmpty
    case "window_control": return ["", "focus"].contains((args["action"]?.stringValue ?? "").trimmed().asciiLowercased())
    // These replace what the user has on the clipboard, or write a file.
    case "snippet": return !flag("copy_to_clipboard", true) && args["save_path"] == nil
    case "screenshot": return !flag("copy_to_clipboard", false) && args["save_path"] == nil
    case "open_url":
        // docs.new makes an empty document, mailto: a draft.
        let url = (args["url"]?.stringValue ?? "").trimmed().asciiLowercased()
        let (scheme, rest) = url.splitOnce("://").map { (String($0.0), String($0.1)) } ?? ("https", url)
        let host = String(rest.unicodeScalars.prefix { !["/", "?", "#"].contains($0) })
        return ["http", "https"].contains(scheme) && !url.startsWith("mailto:") && !host.endsWith(".new")
    default: return harmlessTools.contains(tool)
    }
}

final class ActionPermit: @unchecked Sendable {
    /// What the action really did, also when it was stopped halfway.
    struct Journal: Sendable {
        var typed = ""
        var keys: [String] = []
        var clicks = 0
        /// Drags, drawings and other gestures.
        var gestures = 0
        /// The field that had the keyboard.
        var field: UiNode?

        var isEmpty: Bool { typed.isEmpty && keys.isEmpty && clicks == 0 && gestures == 0 }
    }

    /// The field that typed text, pasted content and Return must reach.
    let destination: TypingDestination?
    private let hub: SteeringHub
    let changesContent: Bool
    private let lock = NSLock()
    private var revision: UInt64
    private var isSettled: Bool
    private var revoked = false
    private var begun = false
    private var log = Journal()

    /// `revision` is the one the action was planned at.
    init(_ hub: SteeringHub, revision: UInt64, isSettled: Bool, changesContent: Bool, destination: TypingDestination? = nil) {
        self.hub = hub
        self.revision = revision
        self.isSettled = isSettled
        self.changesContent = changesContent
        self.destination = destination
    }

    /// The loop judged everything up to `revision` and the action may go on. `isSettled` tells whether the user has
    /// finished the sentence.
    func renew(_ revision: UInt64, isSettled: Bool) {
        lock.withLock {
            self.revision = revision
            self.isSettled = isSettled
        }
    }

    /// The user wants something else. Nothing more of this action starts.
    func revoke() { lock.withLock { revoked = true } }

    /// Something was allowed to start.
    var hasBegun: Bool { lock.withLock { begun } }
    var isRevoked: Bool { lock.withLock { revoked } }
    var journal: Journal { lock.withLock { log } }
    func note(_ change: (inout Journal) -> Void) { lock.withLock { change(&log) } }

    private func isOpen() throws -> Bool {
        if hub.isCancelled { throw EvaError("Cancelled by user") }
        // An event sent before this line stops the action, one sent after it came after the action.
        let (latest, speech) = hub.intentAndSpeech
        return try lock.withLock {
            if revoked { throw EvaError("Not run: the user changed the request.") }
            let isOpen = latest == revision
                && (!changesContent || (isSettled && !speech.holdsActions(limit: speechHoldLimit)))
            if isOpen { begun = true }
            return isOpen
        }
    }

    /// Longer than any pause the loop allows, so this only ends a wait that nobody looks after.
    private static let patience = Duration.seconds(30)
    private func giveUp() -> EvaError { EvaError("Not run: no answer about what the user said.") }

    /// Call right before each input. Blocks while something the user said is open. Returns whether it had to wait.
    @discardableResult
    func check() throws -> Bool {
        if try isOpen() { return false }
        let deadline = ContinuousClock.now + Self.patience
        while try !isOpen() {
            if .now > deadline { throw giveUp() }
            usleep(3000)
        }
        return true
    }

    /// `check` for code that must not block its thread.
    func wait() async throws {
        let deadline = ContinuousClock.now + Self.patience
        while try !isOpen() {
            if .now > deadline { throw giveUp() }
            try await Task.sleep(for: .milliseconds(3))
        }
    }
}
