import EvaCore
import Testing
@testable import EvaProviders

@Suite struct DecisionTests {
    private func steps(_ raw: String) throws -> (thought: String?, steps: [PlannedStep]) {
        guard case .steps(let thought, let steps) = try extractDecision(raw) else { throw EvaError("expected steps") }
        return (thought, steps)
    }

    @Test func parsesSingleBatchAndFencedDecisions() throws {
        let d1 = try steps(#"{"tool":"open_url","args":{"url":"https://youtube.com"}}"#)
        #expect(d1.steps.count == 1)
        #expect(d1.steps[0].tool == "open_url")

        let d2 = try steps(
            "Sure! Here is the next action:\n```json\n{\"thought\":\"open calc\",\"steps\":[{\"tool\":\"open_app\",\"args\":{\"app\":\"calc\"}}]}\n```")
        #expect(d2.thought == "open calc")
        #expect(d2.steps[0].tool == "open_app")

        guard case .done(_, let summary) = try extractDecision(#"{"tool":"done","args":{"summary":"Computed 42"}}"#)
        else { throw EvaError("expected done") }
        #expect(summary == "Computed 42")

        // Recovers full batch even when a model appends stray trailing `]}`!
        let d4 = try steps(
            #"{"steps":[{"tool":"click","args":{"name":"Pencil"}},{"tool":"click","args":{"x":1955,"y":376}}]}]}"#)
        #expect(d4.steps.count == 2)

        // Parses strict Eva 2 multi-line JSONL records cleanly in sequence order
        let d5 = try steps(
            "{\"thought\":\"Listing apps\"}\n{\"seq\":1,\"op\":\"list_apps\",\"args\":{\"query\":\"calc\"}}\n{\"seq\":2,\"op\":\"done\",\"args\":{\"summary\":\"Listed\"}}\n")
        #expect(d5.thought == "Listing apps")
        #expect(d5.steps.count == 2)
        #expect(d5.steps[0].tool == "list_apps")
        #expect(d5.steps[1].tool == "done")
    }

    @Test func emptyPlanIsValidButNeverHidesARealOne() throws {
        let waiting = #"{"thought":"Waiting to hear which file you mean.","steps":[]}"#
        #expect(try steps(waiting).steps.isEmpty)
        #expect(try steps(#"{"tool":"inspect","args":{}} "# + waiting).steps.count == 1)
        guard case .done = try extractDecision(#"{"steps":[],"done":"Hi"}"#) else { throw EvaError("expected done") }
        #expect(throws: EvaError.self) { try extractDecision(#"{"steps":[{"args":{}}]}"#) }
    }

    /// Cases where `JSONSerialization` is too lenient, and more.
    @Test func acceptsTheSameJSONAsSerde() {
        for bad in [
            "[1,]", #"{"a":1,}"#, "\u{feff}1", #""\ud800""#, "\"a\nb\"", "01", "1.", "1e400", "+1", "[1] x", "", "tru",
            "\u{a0}1", #""\x""#, String(repeating: "[", count: 128) + String(repeating: "]", count: 128),
        ] { #expect(StrictJSON.parse(bad) == nil, "\(bad.debugDescription)") }
        #expect(StrictJSON.parse(#"{"a":1,"a":2}"#) == ["a": 2])
        #expect(StrictJSON.parse(#" ["\ud83d\ude80\u00e9\n/", -5, 1.5e-3, 18446744073709551615, null, true] "#)
            == ["🚀é\n/", -5, 0.0015, .uint(.max), nil, true])
        #expect(StrictJSON.parse(String(repeating: "[", count: 127) + String(repeating: "]", count: 127)) != nil)
        #expect(StrictJSON.leadingString(#""a \"b\"", "steps": ["#) == #"a "b""#)
        #expect(StrictJSON.leadingString(#""unfinished"#) == nil)
    }
}
