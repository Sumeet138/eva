// Session memory: what a fresh provider session is told about earlier work.

import EvaCore

/// Watermarked summary generated asynchronously in the background before context rollover
/// so rotating to a fresh session swaps in compressed history + verbatim delta turns with 0ms stall.
public struct CompactedMemory: Equatable, Sendable {
    public var summary = ""
    public var coveredTurns = 0
    public var coveredActions = 0
    public var elapsedMs: UInt64 = 0

    public init(summary: String = "", coveredTurns: Int = 0, coveredActions: Int = 0, elapsedMs: UInt64 = 0) {
        self.summary = summary
        self.coveredTurns = coveredTurns
        self.coveredActions = coveredActions
        self.elapsedMs = elapsedMs
    }
}

/// The part of a session that a new provider context has to be told about. The totals count everything that
/// ever happened, while the lists keep only the latest entries.
struct SessionMemory {
    var compacted: CompactedMemory?
    var turns: [SessionTurn] = []
    var totalTurns = 0
    var actions: [String] = []
    var totalActions = 0

    private static func lines(_ turns: ArraySlice<SessionTurn>, after covered: Int) -> String {
        turns.enumerated().map { i, turn in "\(covered + i + 1). User: \"\(turn.goal)\" -> \(turn.summary)\n" }.joined()
    }

    /// Actions quote tool results, and those quote the screen.
    private static func lines(_ actions: ArraySlice<String>) -> String {
        ScreenContent.wrap(actions.map { "- \($0)\n" }.joined()) + "\n"
    }

    /// Builds a compact digest input for the background sidecar pre-compactor.
    /// Returns `nil` when there is too little uncovered state (< 3 turns+actions) so short
    /// tasks pay $0 extra tokens and zero sidecar calls.
    func precompactionInput(activeGoal: String) -> String? {
        let coveredTurns = compacted?.coveredTurns ?? 0
        let newTurns = max(totalTurns - coveredTurns, 0)
        let newActions = max(totalActions - (compacted?.coveredActions ?? 0), 0)
        if newTurns + newActions < 3 { return nil }

        var out = ""
        if let summary = compacted?.summary.trimmed(), !summary.isEmpty {
            out += "PRIOR COMPACTED SUMMARY:\n\(summary)\n\n"
        }
        let turns = turns.suffix(newTurns), actions = actions.suffix(newActions)
        if !turns.isEmpty { out += "NEW COMPLETED TURNS:\n\(Self.lines(turns, after: coveredTurns))\n" }
        if !actions.isEmpty { out += "RECENT EXECUTED ACTIONS:\n\(Self.lines(actions))\n" }
        if !activeGoal.trimmed().isEmpty { out += "CURRENT ACTIVE GOAL: \(activeGoal.trimmed())\n" }
        return out
    }

    /// Formats session memory for Turn 1 or after a context rollover.
    /// When a watermarked `CompactedMemory` is present, emits the dense pre-compacted summary
    /// PLUS ONLY the verbatim delta turns & actions executed after the compaction watermark
    /// (zero lost state, zero duplicate tokens, 0ms rollover stall!).
    func promptBlock(includeActions: Bool) -> String {
        var out = ""
        if let compacted, !compacted.summary.trimmed().isEmpty {
            out += "[PRE-COMPACTED SESSION SUMMARY (through turn \(compacted.coveredTurns))]:\n\(compacted.summary.trimmed())\n"
            let turns = turns.suffix(max(totalTurns - compacted.coveredTurns, 0))
            if !turns.isEmpty {
                out += "[RECENT TURNS SINCE COMPACTION]:\n\(Self.lines(turns, after: compacted.coveredTurns))"
            }
            let actions = actions.suffix(max(totalActions - compacted.coveredActions, 0))
            if includeActions && !actions.isEmpty {
                out += "[RECENT ACTIONS SINCE COMPACTION]:\n\(Self.lines(actions))"
            }
            return out
        }
        if !turns.isEmpty { out += "[PRIOR TURNS IN THIS SESSION]:\n\(Self.lines(turns.suffix(6), after: 0))" }
        if includeActions && !actions.isEmpty {
            out += "[RECENT ACTIONS CARRIED OVER]:\n\(Self.lines(actions.suffix(6)))"
        }
        return out
    }

    /// Keeps the 10 latest actions.
    mutating func noteAction(_ action: String) {
        actions.append(action)
        totalActions += 1
        if actions.count > 10 { actions.removeFirst() }
    }
}
