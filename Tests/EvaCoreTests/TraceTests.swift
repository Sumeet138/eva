import Foundation
import Testing
@testable import EvaCore

@Suite struct TraceTests {
    @Test func fourPhrasesShareOneTraceAndKeepTheirSteps() {
        let store = TraceStore(logDirectory: nil)
        let id = store.startRun(RunTrace(goal: "open", provider: "test", model: "model", reasoningEffort: "low"))
        for i in 0..<4 {
            if i > 0 { #expect(store.resume(id, goal: "next") == i) }
            store.pushEvent(id, TraceEvent(step: i, kind: .runStarted, title: "Command", content: ""))
            store.finishRun(id, success: true, summary: "done")
        }
        #expect(store.runs().count == 1)
        #expect(store.latestRun()?.events.count == 4)
        store.startRun(RunTrace(goal: "new", provider: "test", model: "model", reasoningEffort: "low"))
        #expect(store.resume(id, goal: "old") == nil)
    }

    @Test func traceStoreRecordsAndExportsMarkdownAndJson() throws {
        let store = TraceStore(logDirectory: nil)
        let runId = store.startRun(RunTrace(
            goal: "Open YouTube and go to MrBeast", provider: "antigravity", model: "gemini-helium-low",
            reasoningEffort: "low"))
        store.pushEvent(
            runId,
            TraceEvent(step: 1, kind: .toolCall, title: "open_url", content: "Opening YouTube")
                .withTool("open_url", args: ["url": "https://www.youtube.com/@MrBeast/videos"])
                .withDuration(42))
        store.finishRun(runId, success: true, summary: "Navigated to MrBeast videos")

        let run = try #require(store.getRun(runId))
        #expect(run.events.count == 1)
        #expect(run.success == true)
        let md = run.toMarkdown()
        #expect(md.contains("Open YouTube and go to MrBeast"))
        #expect(md.contains("open_url"))
        #expect(md.contains("42 ms"))
        #expect(run.toJsonPretty().contains("gemini-helium-low"))
    }

    @Test func metricsAndPercentileStatsExportCleanly() throws {
        let store = TraceStore(logDirectory: nil)
        let runId = store.startRun(RunTrace(
            goal: "Open YouTube", provider: "antigravity", model: "gemini-helium", reasoningEffort: "low"))
        store.updateMetrics(runId) { m in
            m.readinessMs = 12
            m.firstDispatchMs = 64
            m.executionMs = 70
            m.verificationMs = 28
            m.localActions = 1
            m.startedBeforeSpeechEnd = true
            m.verificationState = .verified
        }
        let md = try #require(store.getRun(runId)).toMarkdown()
        #expect(md.contains("readiness=12ms"))
        #expect(md.contains("first_dispatch=64ms"))
        #expect(md.contains("verify=28ms"))
        #expect(md.contains("pre_speech_end=true"))
        #expect(md.contains("state=verified"))

        let stats = try #require(LatencyStats(samples: [90, 10, 40, 20, 50, 30, 80, 60, 70, 100]))
        #expect(stats.count == 10)
        #expect(stats.minMs == 10)
        #expect(stats.p50Ms == 50)
        #expect(stats.p95Ms == 100)
        #expect(stats.maxMs == 100)
        #expect(LatencyStats(samples: []) == nil)
    }

    // MARK: Swift only

    /// The layout of a `latest-trace.md`.
    @Test func savedTraceJsonLoadsAndExportsTheSameMarkdown() throws {
        let run: RunTrace = try JSONValue(parsing: #"""
            {"run_id": "ab680c81", "goal": "Check", "provider": "p", "model": "m", "reasoning_effort": "low",
             "started_at": "2026-12-28T06:48:05.900733Z", "finished_at": null, "total_ms": 660, "success": true,
             "summary": "ok", "metrics": {"execution_ms": 0, "model_calls": 3, "verification_state": "verified"},
             "events": [{"id": "1", "step": 0, "kind": "dom_snapshot", "title": "DOM", "content": " x ",
                         "tool_name": "t", "tool_args": {"b": 1.5, "a": ["/é\n", true, {}]}, "duration_ms": 1,
                         "timestamp": "2026-12-28T06:48:06.068999Z", "extra": 1}]}
            """#).decode()
        #expect(run.toMarkdown() == #"""
            # Eva Run Trace

            - **Run ID**: `ab680c81`
            - **Goal**: Check
            - **Model**: `p / m (low)`
            - **Started**: `2026-12-28T06:48:05.900733+00:00`
            - **Total Duration**: `660 ms`
            - **Outcome**: SUCCESS
            - **Summary**: ok
            - **Metrics**: `exec=0ms | calls=3 | state=verified`

            ---

            ### [Step 0] DOM (DomSnapshot)
            - Time: `06:48:06.068`
            - Duration: `1 ms`
            - Tool: `t`
            ```json
            {
              "a": [
                "/é\n",
                true,
                {}
              ],
              "b": 1.5
            }
            ```

            x


            """#)
        #expect(try roundTrip(run) == run)
        let json = try JSONValue(encoding: run)
        #expect(json["finished_at"] == .null)
        #expect(json["metrics"]?["readiness_ms"] == nil)
        #expect(json["started_at"] == "2026-12-28T06:48:05.900733Z")
    }

    @Test func subscribersAndTheLatestTraceFileFollowEvents() throws {
        try withTempDir { dir in
            let store = TraceStore(logDirectory: dir)
            let rx = store.subscribe()
            let id = store.startRun(RunTrace(goal: "g", provider: "p", model: "m", reasoningEffort: "low"))
            store.pushEvent(id, TraceEvent(step: 0, kind: .statusUpdate, title: "quiet", content: ""))
            #expect(!dir.file("latest-trace.md").isFile)
            store.pushEvent(id, TraceEvent(step: 1, kind: .error, title: "loud", content: ""))
            let file = try dir.file("latest-trace.md").readText()
            #expect(file.contains("loud"))
            let first = try rx.tryRecv()
            #expect(first?.event.title == "quiet")
            let second = try rx.tryRecv()
            #expect(second?.runId == id)
        }
    }

    @Test func timestampsMatchChrono() throws {
        for text in ["2026-12-28T06:48:05Z", "2024-02-29T23:59:59.120Z", "1969-12-31T23:59:59.000001Z"] {
            #expect(Timestamp.string(try #require(Timestamp.parse(text))) == text)
        }
        #expect(Timestamp.parse("2026-01-01T01:00:00.5+05:30") == Timestamp.parse("2025-12-31T19:30:00.500Z"))
        #expect(Timestamp.parse("2025-02-29T00:00:00Z") == nil)
        #expect(Timestamp.parse("yesterday") == nil)
    }
}
