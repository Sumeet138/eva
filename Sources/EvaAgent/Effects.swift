// What Eva did for the current request, so that a correction can tell the model what to clean up.
//

import EvaAccessibility
import EvaCore
import EvaProviders
import Foundation

/// One action that reached the desktop, completely or in part.
struct Effect: Sendable {
    var text: String
    var startedAt: Date
    /// It typed, pressed, clicked or drew, so there may be something to undo.
    var changesContent: Bool
    var isFinished: Bool

    /// `nil` when nothing reached the desktop. `summary` is the one of the finished action, `nil` if it was stopped.
    init?(
        _ step: PlannedStep, _ journal: ActionPermit.Journal, on target: UiNode?, in window: WindowInfo?,
        startedAt: Date, summary: String?
    ) {
        let isContent = !isHarmless(step.tool, step.args)
        if journal.isEmpty && (summary == nil || passiveTools.contains(step.tool)) { return nil }
        func quote(_ s: String, _ limit: Int = 80) -> String { "\"\(truncateStr(s, limit))\"" }
        let place = target.map { " in the \($0.role) \(quote($0.name))" } ?? ""
        var parts: [String] = []
        if !journal.typed.isEmpty {
            let all = step.args["text"]?.stringValue?.scalarCount ?? 0, count = journal.typed.scalarCount
            parts.append("typed \(quote(journal.typed, 200))"
                + (count < all ? " (\(count) of \(all) characters)" : "") + (place.isEmpty ? " where the cursor was" : place))
        }
        if !journal.keys.isEmpty { parts.append("pressed \(journal.keys.joined(separator: ", "))" + (parts.isEmpty ? place : "")) }
        if journal.clicks > 0 && journal.typed.isEmpty { parts.append("clicked" + place) }
        if parts.isEmpty { parts.append(summary ?? actionLabel(step.tool).asciiLowercased()) }
        text = parts.joined(separator: " and ")
        if let window, !window.title.isEmpty { text += ", window \(quote(window.title)) (\(window.processName))" }
        self.startedAt = startedAt
        changesContent = isContent
        isFinished = summary != nil
        if !isFinished { text += " [stopped before it was finished]" }
    }
}

/// A request that the user took back, for the prompts that follow.
struct Overturned: Sendable {
    enum Reason: Sendable { case corrected, abandoned }

    var reason: Reason
    /// What Eva had understood.
    var goal: String
    var words: String
    var effects: [Effect]
    var dropped = 0
    /// When the user began to say it.
    var saidAt: Date

    var leavesContent: Bool { effects.contains(where: \.changesContent) }

    func promptBlock(hint: String) -> String {
        var out = reason == .corrected
            ? "[CORRECTION]: The user corrected Eva with \"\(words)\". Eva had been working on: \"\(goal)\". That understanding is wrong now. The current goal replaces it; take from it only what the user left open.\n"
            : "[ABANDONED TASK]: Eva was stopped while working on: \"\(goal)\". Do not continue it unless asked.\n"
        if !effects.isEmpty {
            out += "Already done on the desktop under that old understanding, in this order:\n"
            out += ScreenContent.wrap(effects.map {
                "- \($0.text)\($0.startedAt > saidAt ? " [began after the user started to speak, so they may not mean it]" : "")"
            }.joined(separator: "\n")) + "\n"
        }
        if dropped > 0 { out += "\(dropped) more planned step(s) were dropped and did not run.\n" }
        if leavesContent {
            out += reason == .corrected
                ? "FIRST undo what does not belong to the corrected goal, for example delete exactly that text from the field it was typed into, and never send it. Look at the current screen before you do. THEN carry out the corrected goal in the right place.\n"
                : "If text from it is still in a field, delete it before you type there, and never send it.\n"
        }
        return out + hint
    }
}
