import EvaCore
import Testing
@testable import EvaAgent

@Suite struct SearchTests {
    @Test func finishesMateInOneAndLeavesStalematesAlone() throws {
        for fen in ["7k/5Q2/6K1/8/8/8/8/8 w - - 0 1", "8/8/8/8/8/6k1/5q2/7K b - - 0 1"] {
            var board = try Chess.Board(fen: fen)
            let mv = try #require(Search.choose(board, history: [], budget: .milliseconds(50)))
            board.play(mv)
            #expect(board.status == .won)
        }
        let stale = try Chess.Board(fen: "7k/5Q2/6K1/8/8/8/8/8 b - - 0 1")
        #expect(Search.choose(stale, history: [], budget: .milliseconds(5)) == nil)
    }

    @Test func takesAFreeQueenAndStopsOnTime() throws {
        let board = try Chess.Board(fen: "4k3/8/8/3q4/4P3/8/8/4K3 w - - 0 1")
        let started = ContinuousClock.now
        let mv = try #require(Search.choose(board, history: [], budget: .milliseconds(65)))
        #expect(board.san(mv) == "exd5")
        #expect(ContinuousClock.now - started < .seconds(2))
    }
}
