import EvaAccessibility
import EvaCore

/// Only user events can change the stack. Each paused goal owns its progress and verification state.
enum Agenda {
    struct Paused {
        var input: SteerEvent
        var prefix: String
        var actions: [String]
        var lastResult: String
        var window: WindowInfo?
        var verify: Bool
        var passes: Int
        var round: Int
    }

    enum Change: Equatable {
        case interrupt(SteerEvent)
        case replace(SteerEvent)
        case discard
        case dropPrevious
        case dropOriginal
        case stop
        case finished
    }

    /// Extracts the post-reversal tail from a mid-sentence self-reversal like
    /// `"Then on scratch that, open docs and write a story"`.
    static func stripMidSentenceReversal(_ rawText: String) -> String? {
        let raw = clean(rawText)
        let text = Russian.interpret(raw) ?? raw
        for marker in [" scratch that", " never mind", " nevermind", " forget that", " cancel that"] {
            guard let after = text.textAfterLast(marker) else { continue }
            let rest = after.trimmingScalarsStart { [" ", ",", ".", "?", "!"].contains($0) }
            let tail = (rest.strippingPrefix("and ") ?? rest).trimmed()
            if tail.isEmpty { return "" }
            return rawText.fromLastASCIIMatch(of: tail)?.trimmed() ?? tail
        }
        return nil
    }

    private static func clean(_ s: String) -> String {
        s.trimmed()
            .trimmingScalarsEnd { [".", "!", "?", ","].contains($0) }
            .lowercased()
            .replacingText("’", with: "'")
    }

    /// A VAD boundary after a determiner isn't a new task, even if the
    /// recognizer emitted a final transcript for the first half.
    static func unfinishedRequest(_ s: String) -> Bool {
        if Russian.isUnfinished(s) { return true }
        let text = clean(s)
        return [
            "draw a", "draw an", "draw the", "paint a", "sketch a", "open the",
            "find the", "search for", "show me where", "make a", "create a", "like a",
        ].contains { text == $0 || text.endsWith(" \($0)") }
    }

    /// A finished sentence that changes the work already planned, such as "make it red" or "but don't
    /// send it". Steps planned before it are out of date. Added clauses such as "and use blue" are not,
    /// and neither is the rest of the sentence the plan was made from.
    static func revisesPlan(_ plannedFor: SteerEvent, _ ev: SteerEvent) -> Bool {
        let sameUtterance = ev.session != nil && ev.session == plannedFor.session
            && ev.utterance != nil && ev.utterance == plannedFor.utterance
        if !ev.isUserIntent || !ev.isFinal || sameUtterance { return false }
        let raw = clean(ev.text)
        var text = (Russian.interpret(raw) ?? raw)[...]
        let leads = ["okay", "ok", "please", "uh", "um", "so", "well"]
        while let rest = leads.lazy.compactMap({ text.strippingPrefix($0) })
            .first(where: { $0.startsWith(" ") || $0.startsWith(",") }) {
            text = rest.trimmingScalarsStart { $0 == " " || $0 == "," }
        }
        return [
            "make it ", "make that ", "change it ", "change the ", "use ", "click use ", "like use ",
            "i meant ", "i mean ", "but ", "and don't ", "and do not ",
        ].contains { text.startsWith($0) }
    }

    /// What a new event does to the active goal. `nil` keeps the goal and treats the event as part of it.
    static func route(_ active: SteerEvent, _ ev: SteerEvent) -> Change? {
        if !ev.isUserIntent { return nil }
        let raw = clean(ev.text)
        var text = (Russian.interpret(raw) ?? raw)[...]
        while true {
            let before = text
            for lead in [
                "please ", "okay ", "ok ", "alright ", "uh ", "um ", "so ", "well ", "no ", "bro ", "actually ",
                "actually, ", "wait, ",
            ] {
                if let rest = text.strippingPrefix(lead) {
                    text = rest.trimmingScalarsStart { $0 == " " || $0 == "," }
                }
            }
            if text == before { break }
        }
        text = text.strippingSuffix(" please") ?? text

        if [
            "stop", "cancel", "abort", "stop now", "stop everything", "cancel all", "cancel everything",
            "cancel all tasks", "scratch everything",
        ].contains(text) { return .stop }

        for verb in ["scratch", "cancel", "drop", "forget", "skip", "don't do", "do not do", "don't resume"] {
            guard let rest = text.strippingPrefix(verb)?.strippingPrefix(" ") else { continue }
            let target = rest.strippingPrefix("the ") ?? rest
            if ["original task", "first task"].contains(target) { return .dropOriginal }
            if [
                "previous", "previous one", "previous task", "earlier task", "paused task", "last task", "old task",
            ].contains(target) { return .dropPrevious }
        }

        for phrase in [
            "scratch that", "scratch this", "cancel this", "cancel that", "forget that", "forget this",
            "don't do that", "do not do that", "don't do it", "do not do it", "don't do this",
            "cancel the current task", "never mind", "nevermind", "this is good enough", "that's good enough",
            "thats good enough",
        ] {
            guard let tail = text.strippingPrefix(phrase) else { continue }
            let separators: [Unicode.Scalar] = [" ", ",", "."]
            if let next = tail.unicodeScalars.first, !separators.contains(next) { continue }
            let trimmed = tail.trimmingScalarsStart { separators.contains($0) }
            var rest = (trimmed.strippingPrefix("and ") ?? trimmed.strippingPrefix("и ") ?? trimmed).trimmed()[...]
            for word in ["scratches ", "scratch "] {
                while let shorter = rest.strippingPrefix(word) { rest = shorter }
            }
            let request = rest.trimmed()
            // True for an empty request too.
            let isFillerTail = request.splitWhitespace().allSatisfy { word in
                [
                    "task", "one", "anymore", "any", "more", "again", "now", "and", "uh", "um", "can", "could",
                    "would", "you", "please", "okay", "ok", "so", "well", "bro",
                ].contains(word.trimmingScalars { !$0.isAlphanumeric })
            }
            if isFillerTail { return .discard }
            // Keep the user's original casing for paths and text to type.
            return .replace(ev.withText(ev.text.fromLastASCIIMatch(of: request)?.trimmed() ?? request))
        }

        // Mid-sentence self-reversal during streaming speech, e.g.
        // "Open Notepad and actually scratch that, open Calculator and compute 25 * 4"
        // CRITICAL: If we ALREADY replaced onto the post-reversal clause during an earlier
        // partial of this SAME utterance (`active` is already a prefix of `tail`), return nil
        // so subsequent 3-word partials smoothly extend the task instead of restarting every 1.5s!
        if let tail = stripMidSentenceReversal(ev.text) {
            if tail.isEmpty { return .discard }
            let sameLiveUtterance = !active.isFinal
                && active.session != nil && active.session == ev.session
                && active.utterance != nil && active.utterance == ev.utterance
            if sameLiveUtterance {
                let activeNorm = clean(active.text)
                if !activeNorm.isEmpty && clean(tail).startsWith(activeNorm) { return nil }
            }
            return .replace(ev.withText(tail))
        }
        if !active.isFinal && active.session == ev.session && active.utterance == ev.utterance { return nil }
        let activeText = clean(active.text)
        if text == activeText || raw == activeText { return nil }

        if text.endsWith(" instead") || [
            "instead ", "okay now ", "okay, now ", "ok now ", "ok, now ", "now ", "i didn't say ", "i didnt say ",
            "no, not ", "no not ", "not the ", "no, close ", "no close ", "go back to ", "back to ", "return to ",
            "switch back to ", "switch to ", "why did you ", "please close this", "close this app",
            "close the desktop app",
        ].contains(where: { text.startsWith($0) }) { return .replace(ev) }

        if let rest = text.strippingPrefix("also ") ?? text.strippingPrefix("and "),
           ["open ", "launch ", "switch to ", "look up ", "search for "].contains(where: { rest.startsWith($0) }) {
            return .interrupt(ev)
        }
        // About the running request, so never a new one that puts it aside to be resumed later.
        if isExplicitCorrection(ev.text) || repeatsWithPlace(active.text, ev.text) { return nil }
        if active.session != nil && active.session == ev.session && unfinishedRequest(active.text) { return nil }

        // Refinements and the next clause of a spoken command stay with the active goal.
        if [
            "and ", "then ", "also ", "with ", "but ", "make it ", "make that ", "change it ", "change the ", "use ",
            "click use ", "like use ", "no ", "no, ", "wait no", "i meant ", "i mean ", "actually, make ",
            "actually make ", "actually change ", "actually use ",
        ].contains(where: { text.startsWith($0) })
            || ["yes", "no", "ok", "okay", "continue", "go ahead", "yes please"].contains(text) { return nil }
        return .interrupt(ev)
    }
}

extension SteerEvent {
    fileprivate func withText(_ text: String) -> SteerEvent {
        var next = self
        next.text = text
        next.wordCount = text.splitWhitespace().count
        return next
    }
}

extension String {
    /// Byte offset of the last match (`rfind`).
    private func lastByteOffset(of needle: String) -> Int? {
        let hay = Array(utf8), needle = Array(needle.utf8)
        guard hay.count >= needle.count else { return nil }
        return (0...(hay.count - needle.count)).last { hay[$0..<($0 + needle.count)].elementsEqual(needle) }
    }

    fileprivate func textAfterLast(_ marker: String) -> Substring? {
        lastByteOffset(of: marker).map { self[utf8.index(startIndex, offsetBy: $0 + marker.utf8.count)...] }
    }

    /// The text from the last place where its ASCII-lowercased form contains `needle`.
    fileprivate func fromLastASCIIMatch(of needle: String) -> Substring? {
        asciiLowercased().lastByteOffset(of: needle).map { self[utf8.index(startIndex, offsetBy: $0)...] }
    }
}
