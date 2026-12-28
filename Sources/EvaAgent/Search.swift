import EvaCore

/// Time-bounded move selection for computer opponents. No opening book.
enum Search {
    private static let mate = 30000

    private static func value(_ piece: Chess.Piece?) -> Int {
        switch piece {
        case .pawn: 100
        case .knight: 320
        case .bishop: 335
        case .rook: 505
        case .queen: 930
        case .king, nil: 0
        }
    }

    private static func evaluate(_ board: Chess.Board) -> Int {
        let side = board.sideToMove
        let isEndgame = board.occupied.nonzeroBitCount <= 10
        var score = 0
        for color in [side, side.opposite] {
            var subtotal = 0
            for piece in Chess.Piece.allCases {
                let pieces = board.pieces(piece) & board.colors(color)
                subtotal += value(piece) * pieces.nonzeroBitCount
                for square in Squares(bits: pieces) {
                    let f = square & 7, r = color.rank(square >> 3)
                    let center = 14 - abs(2 * f - 7) - abs(2 * r - 7)
                    switch piece {
                    case .pawn: subtotal += r * r * 2 + center
                    case .knight, .bishop: subtotal += center * 4
                    case .king: subtotal += isEndgame ? center * 4 : -center * 2
                    default: subtotal += center
                    }
                }
            }
            score += color == side ? subtotal : -subtotal
        }
        if isEndgame && abs(score) > 350 {
            score += score.signum() * 12 * (7 - Chess.distance(board.king(side), board.king(side.opposite)))
        }
        return score
    }

    /// Best guesses first. Moves with the same key keep their order.
    private static func moves(_ board: Chess.Board, best: Chess.Move?) -> [Chess.Move] {
        var all: [(key: Int, move: Chess.Move)] = []
        all.reserveCapacity(40)
        board.generateMoves { list in
            list.forEach { m in
                let gain = value(board.piece(on: m.to)) + value(m.promotion)
                let key = m == best ? -50000 : gain > 0 ? value(board.piece(on: m.from)) - 10 * gain : 0
                // Insert behind every move with the same or a lower key.
                var i = all.count
                while i > 0 && all[i - 1].key > key { i -= 1 }
                all.insert((key, m), at: i)
            }
            return false
        }
        return all.map(\.move)
    }

    private struct Run {
        var deadline: ContinuousClock.Instant
        var nodes = 0

        /// `nil` when time is up.
        mutating func score(_ b: Chess.Board, depth: Int, ply: Int, alpha: Int, beta: Int) -> Int? {
            nodes += 1
            if nodes % 128 == 0 && ContinuousClock.now >= deadline { return nil }
            var alpha = alpha
            let check = b.checkers != 0
            let all = moves(b, best: nil)
            if all.isEmpty { return check ? -mate + ply : 0 }
            if b.halfmoveClock >= 100 { return 0 }
            if depth <= 0 && (!check || depth <= -3) {
                let stand = evaluate(b)
                if stand >= beta || depth <= -3 { return stand }
                alpha = max(alpha, stand)
            }
            let theirs = b.colors(b.sideToMove.opposite)
            for mv in all {
                if depth <= 0 && !check && mv.promotion == nil && theirs >> UInt64(mv.to) & 1 == 0 { continue }
                var next = b
                next.playUnchecked(mv)
                guard let reply = score(next, depth: depth - 1, ply: ply + 1, alpha: -beta, beta: -alpha)
                else { return nil }
                if -reply >= beta { return -reply }
                alpha = max(alpha, -reply)
            }
            return alpha
        }
    }

    /// Finish every candidate at the same depth before replacing the previous result.
    static func choose(_ board: Chess.Board, history: [UInt64], budget: Duration) -> Chess.Move? {
        var run = Run(deadline: .now + budget)
        var best: Chess.Move?
        for depth in 1...8 {
            var top = -mate - 1
            var picked: Chess.Move?
            for mv in moves(board, best: best) {
                var child = board
                child.playUnchecked(mv)
                if child.status == .won { return mv }
                let penalty = history.contains(child.hash) ? 80 : 0
                guard let score = run.score(
                    child, depth: depth - 1, ply: 1, alpha: -mate, beta: max(-top - penalty, -mate))
                else { return best ?? picked }
                if -score - penalty > top {
                    top = -score - penalty
                    picked = mv
                }
            }
            best = picked
            if top > mate - 100 || ContinuousClock.now >= run.deadline { break }
        }
        return best
    }
}
