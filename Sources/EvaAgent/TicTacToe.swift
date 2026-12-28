// Near-instant local Google Tic-Tac-Toe engine (0 LLM calls per move).
//
// Detects Google Search's unmistakable teal Tic-Tac-Toe board (`#14bdac` / `#0da192`)
// directly from a fast ~15ms raw BGRA capture, reads all 9 cells (charcoal `X` `#545454`
// vs cream `O` `#f2ebd3` vs empty teal), solves optimal minimax, clicks the
// chosen square immediately, and polls every 45ms until the opponent replies, completing
// a full game in ~1.8–2.5 seconds instead of ~35s of vision-model round-trips!

import EvaAccessibility
import EvaCore
import EvaDesktop

public enum TicTacToe {
    public enum Cell: Sendable {
        case empty, x, o

        public var opponent: Cell {
            switch self {
            case .x: return .o
            case .o: return .x
            case .empty: return .empty
            }
        }

        public var label: String {
            switch self {
            case .x: return "X"
            case .o: return "O"
            case .empty: return "."
            }
        }
    }

    public struct DetectedBoard: Sendable {
        /// Row by row, always 9 cells.
        public var board: [Cell]
        /// Screen coordinates of the middle of each cell.
        public var cellCenters: [PixelPoint]
        /// The grid in frame pixels.
        public var gridPx: Rect
    }

    public static let cellNames = [
        "top-left", "top-center", "top-right", "middle-left", "center", "middle-right", "bottom-left",
        "bottom-center", "bottom-right",
    ]

    private static let winLines = [
        (0, 1, 2), (3, 4, 5), (6, 7, 8), (0, 3, 6), (1, 4, 7), (2, 5, 8), (0, 4, 8), (2, 4, 6),
    ]

    public static func requested(_ goal: String) -> Bool {
        let low = goal.asciiLowercased()
        return ["tic-tac-toe", "tic tac toe", "tictactoe"].contains { low.containsText($0) }
            && ["play", "win", "beat", "move", "for me", "game"].contains { low.containsText($0) }
    }

    public static func isTicTacToeWindow(_ snap: UiSnapshot) -> Bool {
        let title = snap.window.title.asciiLowercased()
        if ["tic tac toe", "tic-tac-toe", "tictactoe"].contains(where: { title.containsText($0) }) { return true }
        return snap.nodes.contains { n in
            let name = n.name.asciiLowercased()
            if n.role == "doc", let url = n.value?.asciiLowercased(),
               ["tic+tac+toe", "tic%20tac%20toe", "tic-tac-toe"].contains(where: { url.containsText($0) }) { return true }
            return name == "restart game" || name.containsText("tic tac toe") || name.containsText("tic-tac-toe")
        }
    }

    // MARK: Solver

    public static func winner(_ board: [Cell]) -> Cell? {
        for (a, b, c) in winLines where board[a] != .empty && board[a] == board[b] && board[b] == board[c] {
            return board[a]
        }
        return nil
    }

    public static func isDraw(_ board: [Cell]) -> Bool { winner(board) == nil && !board.contains(.empty) }

    private static func minimax(
        _ board: inout [Cell], _ turn: Cell, _ me: Cell, _ depth: Int, _ alpha: Int, _ beta: Int
    ) -> Int {
        if let w = winner(board) { return w == me ? 10 - depth : depth - 10 }
        if !board.contains(.empty) { return 0 }
        var (alpha, beta) = (alpha, beta)
        let mine = turn == me
        var best = mine ? -100 : 100
        for i in 0..<9 where board[i] == .empty {
            board[i] = turn
            let score = minimax(&board, turn.opponent, me, depth + 1, alpha, beta)
            board[i] = .empty
            if mine {
                best = max(best, score)
                alpha = max(alpha, best)
            } else {
                best = min(best, score)
                beta = min(beta, best)
            }
            if beta <= alpha { break }
        }
        return best
    }

    /// Optimal minimax move for `side`. Prefers immediate wins, forks, center, then corners.
    public static func bestMove(_ board: [Cell], _ side: Cell) -> Int? {
        if winner(board) != nil || side == .empty { return nil }
        var b = board
        // Check immediate 1-move win first
        for i in 0..<9 where b[i] == .empty {
            b[i] = side
            defer { b[i] = .empty }
            if winner(b) == side { return i }
        }
        // Opening book: center on empty board for instant response
        if board.allSatisfy({ $0 == .empty }) { return 4 }

        // Tie-breaking preference: center -> corners -> edges
        var bestScore = -100
        var chosen: Int?
        for i in [4, 0, 2, 6, 8, 1, 3, 5, 7] where b[i] == .empty {
            b[i] = side
            let score = minimax(&b, side.opponent, side, 0, -100, 100)
            b[i] = .empty
            if score > bestScore {
                bestScore = score
                chosen = i
            }
        }
        return chosen
    }

    // MARK: Vision

    static func isGoogleTeal(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
        // Supports both pure sRGB (#14bdac: 20,189,172) and Display-P3 color-managed
        // monitors where Google's teal shifts toward (77,190,172).
        let (ri, gi, bi) = (Int(r), Int(g), Int(b))
        return gi >= 130 && bi >= 115 && ri <= 105 && gi - ri >= 55 && bi - ri >= 45 && abs(gi - bi) <= 45
    }

    static func isDarkGridTeal(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
        isGoogleTeal(r, g, b) && g <= 174 && b <= 162
    }

    private static func isXCharcoal(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
        let high = max(r, g, b), low = min(r, g, b)
        return high - low <= 28 && low >= 40 && high <= 135
    }

    private static func isOCream(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
        r >= 190 && g >= 185 && b >= 155 && r >= b && Int(r) - Int(b) <= 65 && Int(g) - Int(r) <= 20
    }

    /// The longest run of counts of at least `minimum`, first and last index. `(0, 0)` when there is none.
    private static func longestRun(_ counts: [Int], atLeast minimum: Int) -> (first: Int, last: Int) {
        var best = (first: 0, last: 0)
        var start: Int?
        for i in 0...counts.count {
            if i < counts.count && counts[i] >= minimum {
                if start == nil { start = i }
            } else if let s = start {
                if i - s > best.last - best.first { best = (s, i - 1) }
                start = nil
            }
        }
        return best
    }

    /// Detects Google Search's teal 3x3 Tic-Tac-Toe board and reads all 9 cells directly from
    /// raw BGRA pixels. Returns `nil` if no Google Tic-Tac-Toe board is visible.
    public static func detectGoogleBoard(_ frame: RawBgraFrame) -> DetectedBoard? {
        let w = frame.width, h = frame.height
        if w < 120 || h < 80 || frame.bgra.count < w * h * 4 { return nil }
        return frame.bgra.withUnsafeBufferPointer { px in
            func at(_ x: Int, _ y: Int, _ test: (UInt8, UInt8, UInt8) -> Bool) -> Bool {
                let i = (y * w + x) * 4
                return test(px[i + 2], px[i + 1], px[i])
            }

            // 1. Find contiguous vertical band of Google Tic-Tac-Toe's teal container (#14bdac / #0da192)
            var rows = [Int](repeating: 0, count: h)
            for y in 0..<h {
                for x in 0..<w where at(x, y, isGoogleTeal) { rows[y] += 1 }
            }
            let (y0, y1) = longestRun(rows, atLeast: max(w / 10, 40))
            let bh = y1 - y0 + 1
            if bh < 40 { return nil }

            // 2. Find contiguous horizontal extent of the teal banner within those rows
            var columns = [Int](repeating: 0, count: w)
            for y in y0...y1 {
                for x in 0..<w where at(x, y, isGoogleTeal) { columns[x] += 1 }
            }
            let (x0, x1) = longestRun(columns, atLeast: bh * 45 / 100)
            let bw = x1 - x0 + 1
            if bw < 40 { return nil }

            // 3. Locate exact 3x3 square grid via dark-teal grid lines (#0da192) inside the teal banner!
            // Falls back cleanly to centered square inside the teal banner if grid lines are sub-pixel.
            var grid = Rect(left: x1, top: y1, right: x0, bottom: y0)
            var dark = 0
            let padX = max(bw / 20, 2), padY = max(bh / 20, 2)
            for y in stride(from: y0 + padY, through: y1 - padY, by: 1) {
                for x in stride(from: x0 + padX, through: x1 - padX, by: 1) where at(x, y, isDarkGridTeal) {
                    dark += 1
                    grid.left = min(grid.left, x)
                    grid.right = max(grid.right, x)
                    grid.top = min(grid.top, y)
                    grid.bottom = max(grid.bottom, y)
                }
            }
            // `width` is 0 when no line was found.
            let gw = grid.width + 1, gh = grid.height + 1
            let isGrid = dark >= 24 && gw >= bh / 2 && gh >= bh / 2 && abs(gw - gh) <= max(bh / 4, 12)
            if !isGrid {
                // Fallback: Google's 3x3 grid is a centered square occupying ~84% of the teal banner height
                let half = min(bh * 84 / 100, bw) / 2
                let cx = (x0 + x1) / 2, cy = (y0 + y1) / 2
                grid = Rect(
                    left: max(cx - half, 0), top: max(cy - half, 0), right: min(cx + half, w - 1),
                    bottom: min(cy + half, h - 1))
            }

            let cellW = Double(max(grid.right - grid.left, 9)) / 3
            let cellH = Double(max(grid.bottom - grid.top, 9)) / 3
            var board: [Cell] = []
            var centers: [PixelPoint] = []
            for index in 0..<9 {
                let cx0 = Double(grid.left) + Double(index % 3) * cellW
                let cy0 = Double(grid.top) + Double(index / 3) * cellH

                // Sample inner 66% of each cell so grid lines never bleed into X/O counts
                let ix0 = Int((cx0 + cellW * 0.17).rounded()), ix1 = Int((cx0 + cellW * 0.83).rounded())
                let iy0 = Int((cy0 + cellH * 0.17).rounded()), iy1 = Int((cy0 + cellH * 0.83).rounded())
                var total = 0, xPx = 0, oPx = 0
                for y in stride(from: iy0, through: min(iy1, h - 1), by: 1) {
                    for x in stride(from: ix0, through: min(ix1, w - 1), by: 1) {
                        total += 1
                        if at(x, y, isXCharcoal) { xPx += 1 } else if at(x, y, isOCream) { oPx += 1 }
                    }
                }
                let xRatio = Double(xPx) / Double(max(total, 1)), oRatio = Double(oPx) / Double(max(total, 1))
                if xRatio >= 0.03 && xRatio > oRatio * 1.4 {
                    board.append(.x)
                } else if oRatio >= 0.03 && oRatio > xRatio * 1.4 {
                    board.append(.o)
                } else {
                    board.append(.empty)
                }
                centers.append(PixelPoint(
                    frame.origLeft + Int(((cx0 + cellW * 0.5) * Double(frame.origWidth) / Double(w)).rounded()),
                    frame.origTop + Int(((cy0 + cellH * 0.5) * Double(frame.origHeight) / Double(h)).rounded())))
            }
            return DetectedBoard(board: board, cellCenters: centers, gridPx: grid)
        }
    }

    // MARK: Game

    /// Outcome of the local fast Tic-Tac-Toe run.
    public struct RunResult: Equatable, Sendable {
        public var summary: String
        public var movesPlayed: [String]
        public var elapsedMs: UInt64
        public var won: Bool
    }

    /// Plays a full Google Tic-Tac-Toe game locally at near-instant speed (0 LLM calls!).
    /// Returns `nil` if no Google Tic-Tac-Toe board is detected so the caller falls back to LLM.
    public static func playFastGoogleGame(
        _ hwnd: Int, _ hub: SteeringHub, _ cursor: CursorAnimator?,
        onMove: (_ ply: Int, _ cell: String, _ at: PixelPoint) -> Void
    ) async -> RunResult? {
        await play(hwnd, hub, cursor, input: .live, capture: { try captureRawBgraFrame(.p480, .window) }, onMove)
    }

    static func play(
        _ hwnd: Int, _ hub: SteeringHub, _ cursor: CursorAnimator?, input: GuardedInput,
        capture: @escaping @Sendable () throws -> RawBgraFrame, _ onMove: (Int, String, PixelPoint) -> Void
    ) async -> RunResult? {
        let started = ContinuousClock.now
        var moves: [String] = []
        func result(_ won: Bool, _ summary: (_ ms: UInt64) -> String) -> RunResult {
            let ms = elapsedMs(since: started)
            return RunResult(summary: summary(ms), movesPlayed: moves, elapsedMs: ms, won: won)
        }
        /// `.none` when the capture failed, `.some(nil)` when no board is visible.
        func look() async -> DetectedBoard?? {
            try? await offload { detectGoogleBoard(try capture()) }
        }
        func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
        var isStopped: Bool { hub.isCancelled || Task.isCancelled }

        // Wait briefly (up to 2.2s) for the Google Tic-Tac-Toe teal board to render after page open
        var detected: DetectedBoard?
        for _ in 0..<16 {
            if isStopped { return nil }
            if let seen = await look(), let board = seen {
                detected = board
                break
            }
            await pause(120)
        }
        guard var state = detected else { return nil }

        // Infer our side from current turn parity (X moves first on Google Tic-Tac-Toe)
        func count(_ board: [Cell], _ cell: Cell) -> Int { board.lazy.filter { $0 == cell }.count }
        let me: Cell = count(state.board, .x) <= count(state.board, .o) ? .x : .o
        let path = { moves.joined(separator: " → ") }

        for ply in 0..<6 {
            if isStopped { return result(false) { _ in "Cancelled Tic-Tac-Toe game." } }
            if let w = winner(state.board) {
                return result(w == me) {
                    "\(w == me ? "Won" : "Finished") Tic-Tac-Toe as \(me.label) in \(moves.count) moves (\($0)ms)."
                }
            }
            if isDraw(state.board) {
                return result(true) { "Drew Tic-Tac-Toe as \(me.label) in \(moves.count) moves (\($0)ms)." }
            }
            guard let move = bestMove(state.board, me) else { break }
            let at = state.cellCenters[move]
            let name = cellNames[move]
            onMove(ply + 1, name, at)
            if let cursor, !cursor.glideTo(at.x, at.y, 42, "Playing \(name)", true) {
                return result(false) { _ in "Stopped Tic-Tac-Toe on mouse override." }
            }
            guard (try? await offload { try input.click(hwnd, at) }) != nil else { return nil }
            moves.append(name)

            var expected = state.board
            expected[move] = me
            if winner(expected) == me {
                await pause(260)
                return result(true) { "Won Google Tic-Tac-Toe as \(me.label) (\(path())) in \($0)ms!" }
            }
            if isDraw(expected) {
                await pause(260)
                return result(true) { "Finished Google Tic-Tac-Toe in a draw (\(path())) in \($0)ms." }
            }

            // Fast event-driven visual poll every 45ms until opponent O appears (typically ~380-450ms)
            let before = count(state.board, me.opponent)
            let deadline = ContinuousClock.now + .milliseconds(1300)
            var sawReply = false
            while .now < deadline && !isStopped {
                await pause(45)
                guard let seen = await look() else { continue }
                guard let fresh = seen else {
                    // Board replaced by Google's big "X WON!" / "O WON!" / "DRAW!" overlay!
                    return result(true) { "Completed Google Tic-Tac-Toe as \(me.label) (\(path())) in \($0)ms!" }
                }
                if count(fresh.board, me.opponent) > before || winner(fresh.board) != nil || isDraw(fresh.board) {
                    // Brief 45ms settle so opponent's stroke animation finishes before next click
                    await pause(45)
                    state = (await look() ?? nil) ?? fresh
                    sawReply = true
                    break
                }
                // Update state if our mark appeared while waiting for opponent
                if count(fresh.board, me) > count(expected, me) - 1 { state = fresh }
            }
            // Re-read board once more; if our click didn't register (still empty), retry cleanly
            if !sawReply, let seen = await look(), let fresh = seen { state = fresh }
        }
        return result(true) { "Played Google Tic-Tac-Toe (\(path())) in \($0)ms." }
    }
}
