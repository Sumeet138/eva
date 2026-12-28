import EvaCore
import Testing
@testable import EvaAgent

@Suite struct BotTests {
    @Test func diaRehearsalReplaysAndContinuesAfterScrolling() throws {
        func replay(_ text: String, _ previous: [String]) -> Bot.Position? {
            Bot.replay(text.splitWhitespace().map { String($0) }, previous)
        }
        let (board, moves, hashes) = try #require(replay(
            "1. e4 e6 2. d4 g6 3. Bc4 b6 4. Nf3 Bc5 5. dxc5 a5 6. Qd4 Nf6 7. Bg5 Rg8 8. Bxf6 b5 9. Bxd8 Kxd8 10. Qf6+ Ke8 11. Qxf7+ Kxf7 12. Bxb5 Ke8",
            []))
        #expect(moves.count == 24)
        let move = try #require(Search.choose(board, history: hashes, budget: .milliseconds(65)))
        #expect(board.isLegal(move))
        #expect(replay("12. Bxb5 Ke8", moves) != nil)
        #expect(replay("12. Bxb5 Ke8", []) == nil)
        #expect(replay("1. e4 e6 3. d4", []) == nil)
        #expect(replay("1. e5", []) == nil)
        #expect(replay("1. d4", moves) == nil)
    }

    @Test func requireGameInstruction() {
        #expect(Bot.requested("Checkmate him as fast as you can!"))
        for s in [
            "How can I checkmate?", "don't checkmate", "open chess", "resign and rematch then checkmate",
            "estimate the winner",
        ] { #expect(!Bot.requested(s), "\(s)") }
    }
}
