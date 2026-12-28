import EvaDesktop
import EvaAccessibility
import EvaCore
import Testing
@testable import EvaAgent

@Suite struct TicTacToeTests {
    typealias Cell = TicTacToe.Cell

    @Test func minimaxWinsImmediatelyBlocksThreatsAndNeverLoses() throws {
        // Immediate winning move on top row
        #expect(TicTacToe.bestMove([.x, .x, .empty, .o, .o, .empty, .empty, .empty, .empty], .x) == 2)
        // Must block opponent's immediate win on bottom row
        #expect(TicTacToe.bestMove([.x, .empty, .empty, .empty, .x, .empty, .o, .o, .empty], .x) == 8)
        // Empty board picks center instantly
        #expect(TicTacToe.bestMove([Cell](repeating: .empty, count: 9), .x) == 4)

        // Optimal X vs Optimal O always draws (neither side ever loses)
        var board = [Cell](repeating: .empty, count: 9)
        var turn = Cell.x
        while TicTacToe.winner(board) == nil && !TicTacToe.isDraw(board) {
            board[try #require(TicTacToe.bestMove(board, turn))] = turn
            turn = turn.opponent
        }
        #expect(TicTacToe.isDraw(board))
    }

    /// A 400x240 Google Search frame with a centered teal board + grid + X(4) + O(0).
    private func frame() -> RawBgraFrame {
        let w = 400, h = 240
        var bgra = [UInt8](repeating: 255, count: w * h * 4) // white search page background
        func set(_ x: Int, _ y: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
            let i = (y * w + x) * 4
            (bgra[i], bgra[i + 1], bgra[i + 2], bgra[i + 3]) = (b, g, r, 255)
        }
        // Teal banner: x=40..360, y=30..210
        for y in 30..<210 { for x in 40..<360 { set(x, y, 0x14, 0xbd, 0xac) } }
        // Dark teal grid lines forming 150x150 square: x=125..275, y=45..195
        for y in 45..<195 { for x in [174, 175, 176, 224, 225, 226] { set(x, y, 0x0d, 0xa1, 0x92) } }
        for x in 125..<275 { for y in [94, 95, 96, 144, 145, 146] { set(x, y, 0x0d, 0xa1, 0x92) } }
        // Draw charcoal X in center cell (4): x=185..215, y=105..135
        for d in 0..<28 {
            for t in 0..<3 {
                set(186 + d + t, 106 + d, 0x54, 0x54, 0x54)
                set(214 - d + t, 106 + d, 0x54, 0x54, 0x54)
            }
        }
        // Draw cream O in top-left cell (0): circle centered at (150, 70)
        for y in 54..<86 {
            for x in 134..<166 where (110...220).contains((x - 150) * (x - 150) + (y - 70) * (y - 70)) {
                set(x, y, 0xf2, 0xeb, 0xd3)
            }
        }
        return RawBgraFrame(
            bgra: bgra, width: w, height: h, origLeft: 0, origTop: 0, origWidth: 1600, origHeight: 960)
    }

    @Test func detectsGoogleTealBoardGridAndReadsXAndOCells() throws {
        let found = try #require(TicTacToe.detectGoogleBoard(frame()))
        #expect(found.board[4] == .x)
        #expect(found.board[0] == .o)
        #expect(found.board[8] == .empty)
        #expect(TicTacToe.isGoogleTeal(77, 190, 172)) // Display P3 / color-managed teal
        #expect(TicTacToe.isDarkGridTeal(79, 165, 152))
        #expect(TicTacToe.isDarkGridTeal(80, 137, 128))
        #expect(TicTacToe.requested("Uh, can you open tic-tac-toe on browser and play it for me?"))
        #expect(!TicTacToe.requested("Open tic-tac-toe"))
    }

    @Test func gameSendsNoClickOntoTheConfirmPopup() async throws {
        let board = frame()
        let everywhere = Rect(left: 0, top: 0, right: 1600, bottom: 960)
        let blocked = FakeInput(popup: .init(hwnd: 9, rect: everywhere))
        let refused = await TicTacToe.play(1, SteeringHub(), nil, input: blocked.guarded, capture: { board }) { _, _, _ in }
        #expect(refused == nil)
        #expect(blocked.sent.isEmpty)

        let hub = SteeringHub(), free = FakeInput()
        let played = await TicTacToe.play(1, hub, nil, input: free.guarded, capture: { board }) { _, _, _ in
            hub.requestCancel()
        }
        #expect(free.sent.count == 1)
        #expect(played?.summary == "Cancelled Tic-Tac-Toe game.")
    }
}
