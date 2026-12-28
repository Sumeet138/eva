// Plays the computer on Chess.com, reading the board from the accessibility snapshot.

import EvaAccessibility
import EvaCore
import EvaDesktop
import Foundation

enum Bot {
    typealias Position = (board: Chess.Board, moves: [String], hashes: [UInt64])

    private static let vetoes = [
        "not", "don", "dont", "stop", "avoid", "explain", "show", "how", "if", "suggest", "hint", "analyze", "analyse",
        "resign", "rematch", "instead", "only", "before", "after", "without", "then",
    ]

    static func requested(_ goal: String) -> Bool {
        let words = Set(goal.asciiLowercased().unicodeScalars.split { !$0.isAlphanumeric }.map { String($0) })
        let wantsWin = words.contains("beat") || words.contains("win") || words.contains("play")
        let namesComputer = words.contains("bot") || words.contains("computer")
        return (words.contains("checkmate") || (wantsWin && namesComputer)) && words.isDisjoint(with: vetoes)
    }

    static func isComputerPage(_ s: UiSnapshot) -> Bool {
        let docs = s.nodes.filter { $0.role == "doc" }
        guard docs.count == 1, let url = docs[0].value else { return false }
        let page = url.unicodeScalars.prefix { $0 != "?" && $0 != "#" }
        return ["https://www.chess.com/play/computer", "https://chess.com/play/computer"]
            .contains(String(page).trimmingScalarsEnd { $0 == "/" })
    }

    /// Our side. Dia exposes the player orientation in the Explorer link even with the board drawn on a canvas.
    static func side(_ s: UiSnapshot) -> Chess.Color? {
        guard let url = s.nodes.first(where: { $0.role == "link" && $0.name == "Explorer" })?.value,
              let query = url.strippingPrefix("https://www.chess.com/analysis/explorer?")
        else { return nil }
        let color = query.unicodeScalars.split(separator: "&").lazy
            .compactMap { String($0).strippingPrefix("color=").map(String.init) }.first
        return switch color {
        case "white": .white
        case "black": .black
        default: nil
        }
    }

    static func isActive(_ s: UiSnapshot) -> Bool {
        func button(_ name: String) -> UiNode? { s.nodes.first { $0.role == "btn" && $0.name == name } }
        return isComputerPage(s) && s.nodes.contains { $0.role == "btn" && $0.name == "Resign" && $0.isEnabled }
            && button("Cancel") == nil && !isChessGameOver(s)
    }

    /// Preserves a previously verified prefix only when visible rows still overlap it.
    static func replay(_ names: some Sequence<String>, _ previous: [String]) -> Position? {
        var entries: [String] = []
        /// How many moves of the current row are still to come.
        var expecting: Int?
        var initial = false
        for name in names.lazy.map({ $0.trimmed() }) {
            if name == "Starting Position" { initial = true }
            if isChessMoveNumber(name) {
                guard let number = Int(name.trimmingScalarsEnd { $0 == "." }), number >= 1 else { return nil }
                let ply = (number - 1) * 2
                if entries.isEmpty {
                    if ply > 0 && ply >= previous.count { return nil }
                    entries += previous.prefix(ply)
                }
                if entries.count != ply || expecting != nil { return nil }
                expecting = 2
            } else if let left = expecting {
                guard isChessSanMove(name) else { return nil }
                entries.append(String(name.trimmingScalarsEnd { $0 == "!" || $0 == "?" }))
                expecting = left == 1 ? nil : 1
            }
        }
        if expecting == 2 || (entries.isEmpty && !initial) || !entries.starts(with: previous) { return nil }
        var board = Chess.Board.start
        var hashes = [board.hash]
        for san in entries {
            guard let move = board.parseSan(san.replacingText("0", with: "O")), board.isLegal(move) else { return nil }
            board.playUnchecked(move)
            hashes.append(board.hash)
        }
        return (board, entries, hashes)
    }

    static func position(_ s: UiSnapshot, _ previous: [String]) -> Position? {
        replay(s.nodes.lazy.filter { $0.role == "text" }.map(\.name), previous)
    }

    final class Game: @unchecked Sendable {
        private let hwnd: Int
        private let color: Chess.Color
        private let rect: Rect
        private var board: Chess.Board
        private var history: [UInt64]
        private(set) var moves: [String]

        /// `nil` when `s` shows no running computer game whose moves can be read.
        init?(_ s: UiSnapshot, _ desktop: HarnessDesktop) async {
            guard Bot.isActive(s), let color = Bot.side(s) else { return nil }
            var found = Bot.position(s, [])
            if found == nil {
                guard let doc = s.nodes.first(where: { $0.role == "doc" }),
                      let rows = try? await desktop.readTextRows(doc.id), let full = Bot.replay(rows, [])
                else { return nil }
                // Confirm that today's visible tail agrees with the history we just read.
                found = Bot.position(s, full.moves)
            }
            guard let found, let rect = chessBoardRect(s) else { return nil }
            hwnd = s.window.hwnd
            self.color = color
            self.rect = rect
            (board, moves, history) = found
        }

        func next() -> Chess.Move? {
            board.sideToMove == color ? Search.choose(board, history: history, budget: .milliseconds(65)) : nil
        }

        func label(_ move: Chess.Move) -> String { board.san(move) }

        /// Plays `move`, if there is one, and waits for the computer's reply. `won` is set once the game ended.
        func play(
            _ move: Chess.Move?, _ desktop: HarnessDesktop, _ input: GuardedInput, _ cursor: CursorAnimator?
        ) async throws -> (snapshot: UiSnapshot, won: Bool?) {
            var expected = board
            var required = moves.count
            if let move {
                let squares = Array(board.uci(move).utf8.prefix(4)).map(Int.init)
                for i in [0, 2] {
                    var file = squares[i] - 97, rank = 56 - squares[i + 1]
                    if color == .black { (file, rank) = (7 - file, 7 - rank) }
                    let at = PixelPoint(
                        rect.left + (2 * file + 1) * rect.width / 16, rect.top + (2 * rank + 1) * rect.height / 16)
                    if let cursor, !cursor.glideTo(at.x, at.y, 55, label(move), true) {
                        throw EvaError("Cancelled by user.")
                    }
                    try await offload { [hwnd] in
                        if hwnd == 0 || desktop.foreground() != hwnd {
                            throw EvaError("Target window changed before tap.")
                        }
                        try input.click(hwnd, at)
                    }
                    try await Task.sleep(for: .milliseconds(12))
                }
                expected.playUnchecked(move)
                required += 1
            }
            let started = ContinuousClock.now
            while true {
                let s = try await desktop.snapshotForeground(240)
                guard s.window.hwnd == hwnd, Bot.isComputerPage(s) else {
                    throw EvaError("Computer board left the foreground.")
                }
                if let now = Bot.position(s, moves), now.moves.count >= required {
                    guard now.hashes[required] == expected.hash else {
                        throw EvaError("The recorded move differed from the selected move.")
                    }
                    let status = now.board.status
                    if status != .ongoing || isChessGameOver(s) {
                        moves = now.moves
                        return (s, status == .won && now.board.sideToMove != color)
                    }
                    if now.board.sideToMove == color, now.moves.count == required + 1, Bot.isActive(s),
                       Bot.side(s) == color {
                        guard chessBoardRect(s) == rect else { throw EvaError("Board layout changed.") }
                        (board, moves, history) = now
                        return (s, nil)
                    }
                }
                guard ContinuousClock.now - started < .seconds(8) else {
                    throw EvaError("Could not verify the computer's reply. Stopped before repeating a move.")
                }
                try await Task.sleep(for: .milliseconds(55))
            }
        }
    }
}
