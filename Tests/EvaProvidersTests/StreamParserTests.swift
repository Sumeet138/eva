import EvaCore
import Testing
@testable import EvaProviders

@Suite struct StreamParserTests {
    private func action(_ event: StreamParseEvent) throws -> StreamedAction {
        guard case .action(let action) = event else { throw EvaError("unexpected: \(event)") }
        return action
    }

    private func isRejection(_ events: [StreamParseEvent]) -> Bool {
        if events.count == 1, case .rejected = events[0] { true } else { false }
    }

    @Test func streamsStrictJsonlRecordsAcrossSplitChunksAndNormalizesWaitFor() throws {
        var parser = StreamingActionParser()
        #expect(parser.pushChunk("{\"seq\":1,\"op\":\"open_url\",\"url\":\"https://www.you").isEmpty)
        let ev1 = parser.pushChunk("tube.com/\"}\n{\"seq\":2,\"op\":\"wait_for\",\"role\":")
        #expect(ev1.count == 1)
        let first = try action(ev1[0])
        #expect(first.seq == 1)
        #expect(first.step.tool == "open_url")
        #expect(first.invalidatesElements)
        #expect(!first.isConsequential)

        let ev2 = parser.pushChunk("\"combo\",\"name\":\"Search\",\"timeout_ms\":3000}\n")
        #expect(ev2.count == 1)
        let second = try action(ev2[0])
        #expect(second.seq == 2)
        #expect(second.step.tool == "wait")
        #expect(second.step.args["wait_for"] == "Search")
        #expect(second.step.args["ms"] == 3000)
        #expect(parser.finish().isEmpty)
        #expect(!parser.hasFailed)
    }

    @Test func streamsIndividualStepsFromEnvelopeArrayBeforeResponseCompletes() throws {
        var parser = StreamingActionParser()
        let e1 = parser.pushChunk(
            #"{"thought":"Open YouTube","steps":[{"tool":"open_url","args":{"url":"https://www.youtube.com/"}}"#)
        #expect(e1.contains(.thought("Open YouTube")))
        #expect(e1.contains { (try? action($0)).map { $0.seq == 1 && $0.step.tool == "open_url" } ?? false })

        // Second step arrives incrementally before the array even closes!
        let e2 = parser.pushChunk(#",{"tool":"click","args":{"name":"Send"}}"#)
        #expect(e2.count == 1)
        let click = try action(e2[0])
        #expect(click.seq == 2)
        #expect(click.isConsequential, "clicking Send must be flagged consequential")

        let e3 = parser.pushChunk(#",{"tool":"done","args":{"summary":"All set"}}]}"#)
        #expect(e3 == [.done(seq: 3, summary: "All set")])
    }

    @Test func rejectsConflictingSeqUnknownOpsAndTrailingProse() {
        // Conflicting / duplicate seq
        var p1 = StreamingActionParser()
        #expect(p1.pushChunk("{\"seq\":1,\"op\":\"open_url\",\"url\":\"https://youtube.com\"}\n").count == 1)
        #expect(isRejection(p1.pushChunk("{\"seq\":1,\"op\":\"open_app\",\"app\":\"calc\"}\n")))
        #expect(p1.hasFailed)

        // Disallowed shell op
        var p2 = StreamingActionParser()
        #expect(isRejection(p2.pushChunk("{\"seq\":1,\"op\":\"run_shell\",\"cmd\":\"rm -rf /\"}\n")))

        // Trailing prose after done
        var p3 = StreamingActionParser()
        #expect(p3.pushChunk("{\"seq\":1,\"done\":\"Finished\"}\n") == [.done(seq: 1, summary: "Finished")])
        #expect(isRejection(p3.pushChunk("Hope that helps!")))
    }

    @Test func macSendAndDeleteShortcutsNeedAuthorization() {
        for keys in ["cmd+enter", "Cmd+Return", "cmd+option+delete", "ctrl+enter"] {
            #expect(isConsequentialStep("hotkey", ["keys": .string(keys)]), "\(keys)")
        }
        #expect(!isConsequentialStep("hotkey", ["keys": "cmd+c"]))
    }
    @Test func handlesEveryChunkBoundaryAndFences() {
        let reply = "```json\n{\"thought\":\"Café 🚀\",\"steps\":[{\"tool\":\"open_app\",\"args\":{\"app\":\"a}\\\"{\"}}, {\"tool\":\"done\",\"args\":{\"summary\":\"ok\"}}]}\n```"
        var whole = StreamingActionParser()
        let expected = whole.pushChunk(reply)
        #expect(expected.count == 3)
        var parser = StreamingActionParser()
        // The opening fence itself must arrive in one chunk.
        var events = parser.pushChunk("```")
        for scalar in reply.unicodeScalars.dropFirst(3) { events += parser.pushChunk(String(scalar)) }
        #expect(events.prefix(3) == expected[...])

        var backtick = StreamingActionParser()
        #expect(backtick.pushChunk("`").isEmpty && backtick.hasFailed)
        var prose = StreamingActionParser()
        #expect(prose.pushChunk("Sure!").isEmpty)
        #expect(prose.hasFailed)
        var comma = StreamingActionParser()
        #expect(isRejection(comma.pushChunk("{\"tool\":\"wait\",\"args\":{},}\n")))
        var large = StreamingActionParser()
        #expect(isRejection(large.pushChunk(String(repeating: " ", count: maxStreamRecordBytes * 4 + 1))))
    }
}
