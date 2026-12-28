import EvaCore

/// The part of the `cozy-chess` 0.3.4 crate that Eva uses: legal moves, game status and move notation.
/// Moves are generated in the same order, because equal scores are broken by order.
/// Not ported: Chess960 setups and Shredder-FEN. Hash values differ from the crate and are only comparable
/// within one run.
enum Chess {
    /// a1 is 0, b1 is 1, h8 is 63.
    typealias Square = Int

    enum Color: Int, CaseIterable, Sendable {
        case white, black

        var opposite: Color { self == .white ? .black : .white }
        /// A rank (0 to 7) seen from this side of the board.
        func rank(_ r: Int) -> Int { self == .white ? r : 7 - r }
    }

    enum Piece: Int, CaseIterable, Sendable {
        case pawn, knight, bishop, rook, queen, king

        var letter: Character { Array("pnbrqk")[rawValue] }

        init?(letter: Character) {
            guard let i = Array("pnbrqk").firstIndex(of: letter) else { return nil }
            self.init(rawValue: i)
        }
    }

    /// Castling is written as the king capturing its own rook.
    struct Move: Hashable, Sendable {
        var from: Square
        var to: Square
        var promotion: Piece?

        init(from: Square, to: Square, promotion: Piece? = nil) {
            self.from = from
            self.to = to
            self.promotion = promotion
        }
    }

    enum GameStatus: Sendable { case won, drawn, ongoing }

    struct PieceMoves {
        var piece: Piece
        var from: Square
        var to: UInt64

        func forEach(_ body: (Move) -> Void) {
            for square in Squares(bits: to) {
                if piece == .pawn && (square < 8 || square >= 56) {
                    for promotion in [Piece.knight, .bishop, .rook, .queen] {
                        body(Move(from: from, to: square, promotion: promotion))
                    }
                } else {
                    body(Move(from: from, to: square))
                }
            }
        }
    }

    static func name(_ square: Square) -> String { "\(fileLetter(square & 7))\((square >> 3) + 1)" }
    static func distance(_ a: Square, _ b: Square) -> Int {
        max(abs((a & 7) - (b & 7)), abs((a >> 3) - (b >> 3)))
    }
    fileprivate static func fileLetter(_ file: Int) -> Character { Array("abcdefgh")[file] }
}

/// The set squares of a bitboard, lowest first.
struct Squares: Sequence, IteratorProtocol {
    var bits: UInt64

    mutating func next() -> Int? {
        if bits == 0 { return nil }
        defer { bits &= bits - 1 }
        return bits.trailingZeroBitCount
    }
}

private func bit(_ square: Int) -> UInt64 { 1 << UInt64(square) }

// MARK: Attack tables

private enum Attacks {
    static let knight = steps([(-1, 2), (1, 2), (2, 1), (2, -1), (1, -2), (-1, -2), (-2, -1), (-2, 1)])
    static let king = steps([(0, 1), (1, 1), (1, 0), (1, -1), (0, -1), (-1, -1), (-1, 0), (-1, 1)])
    static let whitePawn = steps([(-1, 1), (1, 1)])
    static let blackPawn = steps([(-1, -1), (1, -1)])

    // Up the board means a higher square number, so the nearest blocker is the lowest bit.
    private static let north = ray(0, 1), east = ray(1, 0), northEast = ray(1, 1), northWest = ray(-1, 1)
    private static let south = ray(0, -1), west = ray(-1, 0), southWest = ray(-1, -1), southEast = ray(1, -1)

    static let rookRays = (0..<64).map { rook($0, 0) }
    static let bishopRays = (0..<64).map { bishop($0, 0) }

    /// Squares strictly between two aligned squares, indexed `from * 64 + to`.
    static let between = pairs { a, b in
        for (rays, moves) in [(rookRays, rook), (bishopRays, bishop)] where rays[a] & bit(b) != 0 {
            return moves(a, bit(b)) & moves(b, bit(a))
        }
        return 0
    }
    /// The whole line through two aligned squares, indexed `from * 64 + to`.
    static let line = pairs { a, b in
        for rays in [bishopRays, rookRays] where rays[a] & bit(b) != 0 {
            return (rays[a] | bit(a)) & (rays[b] | bit(b))
        }
        return 0
    }

    static func pawn(_ square: Int, _ color: Chess.Color) -> UInt64 {
        color == .white ? whitePawn[square] : blackPawn[square]
    }

    static func rook(_ square: Int, _ blockers: UInt64) -> UInt64 {
        up(north, square, blockers) | up(east, square, blockers)
            | down(south, square, blockers) | down(west, square, blockers)
    }

    static func bishop(_ square: Int, _ blockers: UInt64) -> UInt64 {
        up(northEast, square, blockers) | up(northWest, square, blockers)
            | down(southWest, square, blockers) | down(southEast, square, blockers)
    }

    private static func up(_ rays: [UInt64], _ square: Int, _ blockers: UInt64) -> UInt64 {
        let hit = rays[square] & blockers
        return hit == 0 ? rays[square] : rays[square] ^ rays[hit.trailingZeroBitCount]
    }

    private static func down(_ rays: [UInt64], _ square: Int, _ blockers: UInt64) -> UInt64 {
        let hit = rays[square] & blockers
        return hit == 0 ? rays[square] : rays[square] ^ rays[63 - hit.leadingZeroBitCount]
    }

    private static func offset(_ square: Int, _ df: Int, _ dr: Int) -> Int? {
        let f = (square & 7) + df, r = (square >> 3) + dr
        return (0..<8).contains(f) && (0..<8).contains(r) ? r * 8 + f : nil
    }

    private static func steps(_ deltas: [(Int, Int)]) -> [UInt64] {
        (0..<64).map { s in deltas.reduce(0) { $0 | (offset(s, $1.0, $1.1).map(bit) ?? 0) } }
    }

    private static func ray(_ df: Int, _ dr: Int) -> [UInt64] {
        (0..<64).map { s in
            var bits: UInt64 = 0, at = s
            while let next = offset(at, df, dr) {
                bits |= bit(next)
                at = next
            }
            return bits
        }
    }

    private static func pairs(_ value: (Int, Int) -> UInt64) -> [UInt64] {
        (0..<4096).map { value($0 >> 6, $0 & 63) }
    }
}

/// Random numbers for position hashes: 768 piece squares, 16 castling rooks, 8 en passant files, side to move.
private let zobrist: [UInt64] = {
    var state: UInt64 = 0x7369_7874_6565_6E20
    return (0..<793).map { _ in
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}()

// MARK: Board

extension Chess {
    struct CastleRights: Equatable, Sendable {
        /// Rook files.
        var short: Int?
        var long: Int?
    }

    struct Board: Sendable {
        static let start = try! Board(fen: "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1")

        private var pawns: UInt64 = 0, knights: UInt64 = 0, bishops: UInt64 = 0
        private var rooks: UInt64 = 0, queens: UInt64 = 0, kings: UInt64 = 0
        private var white: UInt64 = 0, black: UInt64 = 0
        private var whiteRights = CastleRights(), blackRights = CastleRights()
        private var pinned: UInt64 = 0

        private(set) var checkers: UInt64 = 0
        private(set) var sideToMove = Color.white
        private(set) var enPassantFile: Int?
        private(set) var halfmoveClock = 0
        private(set) var fullmoveNumber = 1
        private(set) var hash: UInt64 = 0

        var occupied: UInt64 { white | black }

        func pieces(_ piece: Piece) -> UInt64 {
            switch piece {
            case .pawn: pawns
            case .knight: knights
            case .bishop: bishops
            case .rook: rooks
            case .queen: queens
            case .king: kings
            }
        }

        func colors(_ color: Color) -> UInt64 { color == .white ? white : black }
        func castleRights(_ color: Color) -> CastleRights { color == .white ? whiteRights : blackRights }
        func king(_ color: Color) -> Square { (kings & colors(color)).trailingZeroBitCount }

        func piece(on square: Square) -> Piece? {
            let b = bit(square)
            if occupied & b == 0 { return nil }
            if pawns & b != 0 { return .pawn }
            if knights & b != 0 { return .knight }
            if bishops & b != 0 { return .bishop }
            if rooks & b != 0 { return .rook }
            return queens & b != 0 ? .queen : .king
        }

        /// `won` means the side to move is checkmated.
        var status: GameStatus {
            if generateMoves({ _ in true }) { return halfmoveClock < 100 ? .ongoing : .drawn }
            return checkers == 0 ? .drawn : .won
        }

        // MARK: Changing the board

        private mutating func toggle(_ piece: Piece, _ color: Color, _ square: Square) {
            let b = bit(square)
            switch piece {
            case .pawn: pawns ^= b
            case .knight: knights ^= b
            case .bishop: bishops ^= b
            case .rook: rooks ^= b
            case .queen: queens ^= b
            case .king: kings ^= b
            }
            if color == .white { white ^= b } else { black ^= b }
            hash ^= zobrist[(color.rawValue * 6 + piece.rawValue) * 64 + square]
        }

        private mutating func setRook(_ color: Color, short: Bool, _ file: Int?) {
            let path: WritableKeyPath<CastleRights, Int?> = short ? \.short : \.long
            var rights = castleRights(color)
            for file in [rights[keyPath: path], file] {
                if let file { hash ^= zobrist[768 + color.rawValue * 8 + file] }
            }
            rights[keyPath: path] = file
            if color == .white { whiteRights = rights } else { blackRights = rights }
        }

        private mutating func removeRights(_ color: Color) {
            if castleRights(color) == CastleRights() { return }
            setRook(color, short: true, nil)
            setRook(color, short: false, nil)
        }

        /// The rook that could castle from `file` moved or was captured.
        private mutating func removeRook(_ color: Color, file: Int) {
            let rights = castleRights(color)
            if file == rights.short {
                setRook(color, short: true, nil)
            } else if file == rights.long {
                setRook(color, short: false, nil)
            }
        }

        private mutating func setEnPassant(_ file: Int?) {
            if let old = enPassantFile { hash ^= zobrist[784 + old] }
            if let file { hash ^= zobrist[784 + file] }
            enPassantFile = file
        }

        private mutating func toggleSide() {
            sideToMove = sideToMove.opposite
            hash ^= zobrist[792]
        }

        mutating func play(_ mv: Move) {
            precondition(isLegal(mv), "Illegal chess move")
            playUnchecked(mv)
        }

        /// `mv` must be legal.
        mutating func playUnchecked(_ mv: Move) {
            let color = sideToMove, other = color.opposite
            let moved = piece(on: mv.from)!
            let isCastle = colors(color) & bit(mv.to) != 0
            let victim = isCastle ? nil : piece(on: mv.to)

            halfmoveClock = moved == .pawn || victim != nil ? 0 : min(halfmoveClock + 1, 100)
            if color == .black { fullmoveNumber = min(fullmoveNumber + 1, Int(UInt16.max)) }

            var newEnPassant: Int?
            if isCastle {
                let home = color.rank(0) * 8
                let isShort = mv.from < mv.to
                toggle(.king, color, mv.from)
                toggle(.rook, color, mv.to)
                toggle(.king, color, home + (isShort ? 6 : 2))
                toggle(.rook, color, home + (isShort ? 5 : 3))
                removeRights(color)
            } else {
                toggle(moved, color, mv.from)
                if let victim {
                    toggle(victim, other, mv.to)
                    if mv.to >> 3 == other.rank(0) { removeRook(other, file: mv.to & 7) }
                }
                toggle(mv.promotion ?? moved, color, mv.to)
                switch moved {
                case .pawn:
                    if abs(mv.to - mv.from) == 16 {
                        newEnPassant = mv.to & 7
                    } else if victim == nil && mv.to & 7 != mv.from & 7 {
                        toggle(.pawn, other, (mv.from & ~7) + (mv.to & 7))
                    }
                case .king: removeRights(color)
                case .rook: if mv.from >> 3 == color.rank(0) { removeRook(color, file: mv.from & 7) }
                default: break
                }
            }
            setEnPassant(newEnPassant)
            toggleSide()
            (checkers, pinned) = checkersAndPins(other)
        }

        /// Pieces that give check to `color`, and the single pieces that stand between a slider and its king.
        private func checkersAndPins(_ color: Color) -> (UInt64, UInt64) {
            let king = king(color), theirs = colors(color.opposite), all = occupied
            var checkers = theirs & (Attacks.knight[king] & knights | Attacks.pawn(king, color) & pawns)
            var pinned: UInt64 = 0
            let sliders = theirs
                & (Attacks.bishopRays[king] & (bishops | queens) | Attacks.rookRays[king] & (rooks | queens))
            for slider in Squares(bits: sliders) {
                let between = Attacks.between[slider * 64 + king] & all
                if between == 0 {
                    checkers |= bit(slider)
                } else if between & (between - 1) == 0 {
                    pinned |= between
                }
            }
            return (checkers, pinned)
        }

        // MARK: Legal moves

        func isLegal(_ mv: Move) -> Bool {
            var found = false
            generateMoves(for: bit(mv.from)) { moves in
                if moves.to & bit(mv.to) != 0 { moves.forEach { if $0 == mv { found = true } } }
                return found
            }
            return found
        }

        /// Calls `listener` for each piece on `mask` that can move, until it returns `true`.
        @discardableResult
        func generateMoves(for mask: UInt64 = .max, _ listener: (PieceMoves) -> Bool) -> Bool {
            let inCheck = checkers != 0
            if checkers & (checkers &- 1) != 0 { return kingMoves(mask, inCheck: true, listener) }

            let color = sideToMove
            let king = king(color), ours = colors(color), theirs = colors(color.opposite), all = occupied
            // In check, a move has to block or capture the checker.
            let targets = ~ours
                & (inCheck ? Attacks.between[checkers.trailingZeroBitCount * 64 + king] | checkers : .max)

            /// Free pieces first. A pinned piece can still move along the pin, unless there is a check.
            func add(_ piece: Piece, _ moves: (Square) -> UInt64) -> Bool {
                let from = pieces(piece) & ours & mask
                for square in Squares(bits: from & ~pinned) {
                    let to = moves(square) & targets
                    if to != 0 && listener(PieceMoves(piece: piece, from: square, to: to)) { return true }
                }
                if inCheck { return false }
                for square in Squares(bits: from & pinned) {
                    let to = moves(square) & targets & Attacks.line[king * 64 + square]
                    if to != 0 && listener(PieceMoves(piece: piece, from: square, to: to)) { return true }
                }
                return false
            }

            return add(.pawn) { pawnQuiets($0, color, all) | Attacks.pawn($0, color) & theirs }
                || enPassantMoves(mask, listener)
                || add(.knight) { Attacks.knight[$0] }
                || add(.bishop) { Attacks.bishop($0, all) }
                || add(.rook) { Attacks.rook($0, all) }
                || add(.queen) { Attacks.bishop($0, all) | Attacks.rook($0, all) }
                || kingMoves(mask, inCheck: inCheck, listener)
        }

        private func pawnQuiets(_ square: Square, _ color: Color, _ blockers: UInt64) -> UInt64 {
            let step = color == .white ? 8 : -8
            let one = bit(square + step)
            if blockers & one != 0 { return 0 }
            if square >> 3 != color.rank(1) { return one }
            return one | bit(square + 2 * step) & ~blockers
        }

        private func enPassantMoves(_ mask: UInt64, _ listener: (PieceMoves) -> Bool) -> Bool {
            guard let file = enPassantFile else { return false }
            let color = sideToMove, other = color.opposite, king = king(color), theirs = colors(other)
            let to = other.rank(2) * 8 + file, victim = other.rank(3) * 8 + file
            for from in Squares(bits: Attacks.pawn(to, other) & pawns & colors(color) & mask) {
                // Try the capture, because it opens two squares of a line at once.
                let all = occupied ^ bit(victim) ^ bit(from) | bit(to)
                if Attacks.bishop(king, all) & theirs & (bishops | queens) != 0 { continue }
                if Attacks.rook(king, all) & theirs & (rooks | queens) != 0 { continue }
                if listener(PieceMoves(piece: .pawn, from: from, to: bit(to))) { return true }
            }
            return false
        }

        private func kingMoves(_ mask: UInt64, inCheck: Bool, _ listener: (PieceMoves) -> Bool) -> Bool {
            let color = sideToMove, king = king(color)
            if mask & bit(king) == 0 { return false }
            var moves: UInt64 = 0
            for to in Squares(bits: Attacks.king[king] & ~colors(color)) where kingIsSafe(on: to) { moves |= bit(to) }
            if !inCheck {
                let rights = castleRights(color), home = color.rank(0) * 8
                if let rook = rights.short, canCastle(home + rook, kingTo: home + 6, rookTo: home + 5) {
                    moves |= bit(home + rook)
                }
                if let rook = rights.long, canCastle(home + rook, kingTo: home + 2, rookTo: home + 3) {
                    moves |= bit(home + rook)
                }
            }
            return moves != 0 && listener(PieceMoves(piece: .king, from: king, to: moves))
        }

        private func kingIsSafe(on square: Square) -> Bool {
            let color = sideToMove, theirs = colors(color.opposite)
            let all = occupied ^ (kings & colors(color)) | bit(square)
            return Attacks.bishop(square, all) & theirs & (bishops | queens) == 0
                && Attacks.rook(square, all) & theirs & (rooks | queens) == 0
                && Attacks.knight[square] & theirs & knights == 0
                && Attacks.king[square] & theirs & kings == 0
                && Attacks.pawn(square, color) & theirs & pawns == 0
        }

        private func canCastle(_ rook: Square, kingTo: Square, rookTo: Square) -> Bool {
            let king = king(sideToMove)
            let blockers = occupied ^ bit(king) ^ bit(rook)
            let mustBeSafe = Attacks.between[king * 64 + kingTo] | bit(kingTo)
            let mustBeEmpty = mustBeSafe | Attacks.between[king * 64 + rook] | bit(rookTo)
            return pinned & bit(rook) == 0 && blockers & mustBeEmpty == 0
                && Squares(bits: mustBeSafe).allSatisfy { kingIsSafe(on: $0) }
        }
    }
}

// MARK: Notation

extension Chess.Board {
    init(fen: String) throws {
        let invalid = EvaError("Invalid FEN: \(fen)")
        let fields = fen.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let rows = fields[0].split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 6, rows.count == 8 else { throw invalid }
        for (i, row) in rows.enumerated() {
            var file = 0
            for c in row {
                if let empty = c.wholeNumberValue {
                    file += empty
                } else {
                    guard file < 8, let piece = Chess.Piece(letter: Character(c.lowercased())) else { throw invalid }
                    toggle(piece, c.isUppercase ? .white : .black, (7 - i) * 8 + file)
                    file += 1
                }
            }
            if file != 8 { throw invalid }
        }
        for color in Chess.Color.allCases where (kings & colors(color)).nonzeroBitCount != 1 { throw invalid }

        switch fields[1] {
        case "w": break
        case "b": toggleSide()
        default: throw invalid
        }
        guard checkersAndPins(sideToMove.opposite).0 == 0 else { throw invalid }
        (checkers, pinned) = checkersAndPins(sideToMove)

        for c in fields[2] where fields[2] != "-" {
            guard "KQkq".contains(c) else { throw invalid }
            let color: Chess.Color = c.isUppercase ? .white : .black
            let isShort = c.lowercased() == "k", home = color.rank(0) * 8, rook = isShort ? 7 : 0
            let isSet = isShort ? castleRights(color).short : castleRights(color).long
            let isPlaced = rooks & colors(color) & bit(home + rook) != 0
                && (home + 1..<home + 7).contains(king(color))
            guard isSet == nil, isPlaced else { throw invalid }
            setRook(color, short: isShort, rook)
        }

        if fields[3] != "-" {
            let rank = sideToMove.opposite.rank(2)
            guard let file = (0..<8).first(where: { Chess.name(rank * 8 + $0) == fields[3] }),
                  pawns & colors(sideToMove.opposite) & bit(sideToMove.opposite.rank(3) * 8 + file) != 0
            else { throw invalid }
            setEnPassant(file)
        }
        guard let halfmoves = Int(fields[4]), (0...100).contains(halfmoves),
              let number = Int(fields[5]), (1...Int(UInt16.max)).contains(number) else { throw invalid }
        halfmoveClock = halfmoves
        fullmoveNumber = number
    }

    var fen: String {
        let rows = (0..<8).reversed().map { rank -> String in
            var row = "", empty = 0
            for square in rank * 8..<rank * 8 + 8 {
                guard let piece = piece(on: square) else {
                    empty += 1
                    continue
                }
                if empty > 0 { row += "\(empty)" }
                empty = 0
                row += white(at: square) ? piece.letter.uppercased() : String(piece.letter)
            }
            return empty > 0 ? row + "\(empty)" : row
        }
        let rights = [Chess.Color.white, .black].map { color -> String in
            let r = castleRights(color)
            let text = (r.short == nil ? "" : "k") + (r.long == nil ? "" : "q")
            return color == .white ? text.uppercased() : text
        }.joined()
        let ep = enPassantFile.map { Chess.name(sideToMove.opposite.rank(2) * 8 + $0) } ?? "-"
        return "\(rows.joined(separator: "/")) \(sideToMove == .white ? "w" : "b") \(rights.isEmpty ? "-" : rights) "
            + "\(ep) \(halfmoveClock) \(fullmoveNumber)"
    }

    private func white(at square: Int) -> Bool { colors(.white) & bit(square) != 0 }

    /// The castling rook squares of the side to move.
    private var castlingRooks: (short: Int?, long: Int?) {
        let rights = castleRights(sideToMove), home = sideToMove.rank(0) * 8
        return (rights.short.map { home + $0 }, rights.long.map { home + $0 })
    }

    /// UCI text for a move, with castling as the king's two-square step (`e1g1`).
    func uci(_ mv: Chess.Move) -> String {
        var to = mv.to
        if mv.from == king(sideToMove) {
            if mv.to == castlingRooks.short { to = (to & ~7) + 6 }
            if mv.to == castlingRooks.long { to = (to & ~7) + 2 }
        }
        return Chess.name(mv.from) + Chess.name(to) + (mv.promotion.map { String($0.letter) } ?? "")
    }

    /// Standard algebraic notation. `mv` must be legal.
    func san(_ mv: Chess.Move) -> String {
        var after = self
        after.play(mv)
        let suffix = after.checkers == 0 ? "" : after.status == .won ? "#" : "+"
        let piece = piece(on: mv.from)!
        if piece == .king && mv.to == castlingRooks.long { return "O-O-O" + suffix }
        if piece == .king && mv.to == castlingRooks.short { return "O-O" + suffix }

        let captures = occupied.nonzeroBitCount > after.occupied.nonzeroBitCount
        var ambiguous = piece == .pawn && captures, fileTells = true, rankTells = true
        generateMoves(for: pieces(piece) & colors(sideToMove)) { other in
            if other.from != mv.from && other.to & bit(mv.to) != 0 {
                ambiguous = true
                if other.from & 7 == mv.from & 7 { fileTells = false }
                if other.from >> 3 == mv.from >> 3 { rankTells = false }
            }
            return false
        }
        let from = Chess.name(mv.from)
        var out = piece == .pawn ? "" : piece.letter.uppercased()
        if ambiguous { out += fileTells ? from.prefix(1) : rankTells ? from.suffix(1) : from[...] }
        if captures { out += "x" }
        out += Chess.name(mv.to)
        if let promotion = mv.promotion { out += "=" + promotion.letter.uppercased() }
        return out + suffix
    }

    /// The legal move for standard algebraic notation, or `nil` when it is unreadable, illegal or ambiguous.
    func parseSan(_ text: String) -> Chess.Move? {
        // SAN is easier to parse backwards
        var rest = Array(text)
        func file(_ c: Character?) -> Int? { c.flatMap { Array("abcdefgh").firstIndex(of: $0) } }
        func rank(_ c: Character?) -> Int? { c.flatMap { Array("12345678").firstIndex(of: $0) } }

        if rest.last == "+" || rest.last == "#" { rest.removeLast() }
        var piece = Chess.Piece.pawn
        var from = UInt64.max
        var promotion: Chess.Piece?
        let to: Int
        if rest.last == "O" {
            guard let rook = rest == Array("O-O-O") ? castlingRooks.long : rest == Array("O-O") ? castlingRooks.short : nil
            else { return nil }
            to = rook
            piece = .king
        } else {
            if let c = rest.last, c.isUppercase, let p = Chess.Piece(letter: Character(c.lowercased())) {
                promotion = p
                rest.removeLast()
                if rest.last == "=" { rest.removeLast() }
            }
            guard let r = rank(rest.popLast()), let f = file(rest.popLast()) else { return nil }
            to = r * 8 + f
            if rest.last == "x" { rest.removeLast() }
            if let r = rank(rest.last) {
                from &= 0xFF << UInt64(r * 8)
                rest.removeLast()
            }
            if let f = file(rest.last) {
                from &= 0x0101_0101_0101_0101 << UInt64(f)
                rest.removeLast()
            }
            if let c = rest.popLast() {
                guard c.isUppercase, let p = Chess.Piece(letter: Character(c.lowercased())) else { return nil }
                piece = p
            }
            if !rest.isEmpty { return nil }
        }

        var found: [Chess.Move] = []
        generateMoves(for: pieces(piece) & colors(sideToMove) & from) { moves in
            var moves = moves
            moves.to &= bit(to)
            moves.forEach { if $0.promotion == promotion { found.append($0) } }
            return false
        }
        return found.count == 1 ? found[0] : nil
    }
}
