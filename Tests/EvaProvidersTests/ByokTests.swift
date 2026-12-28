import EvaCore
import Foundation
import Testing
@testable import EvaProviders

@Suite struct ByokTests {
    private func config(_ key: String, _ base: String) -> ByokConfig {
        var c = ByokConfig()
        (c.openaiApiKey, c.anthropicApiKey, c.geminiApiKey) = (key, key, key)
        (c.openaiBaseUrl, c.anthropicBaseUrl, c.geminiBaseUrl) = (base, base, base)
        return c
    }

    @Test func openaiByokStreamsSseAndPreservesMultiturnHistory() async throws {
        let sse1 = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"done\\\":\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"\\\"step1\\\"}\"}}]}\n\ndata: [DONE]\n\n"
        let sse2 = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"done\\\":\\\"step2\\\"}\"}}]}\n\ndata: [DONE]\n\n"
        let server = try MockHTTP([MockHTTP.ok("text/event-stream", sse1), MockHTTP.ok("text/event-stream", sse2)])
        let client = WarmByokClient()
        let cfg = config("sk-test", server.base)
        let r1 = try await client.sendTurn(
            .openAiByok, byok: cfg, req: turn("First turn", system: "SYS", model: "gpt-5.4-mini"))
        #expect(r1.rawText == "{\"done\":\"step1\"}")
        let r2 = try await client.sendTurn(
            .openAiByok, byok: cfg, req: turn("Second turn", system: "SYS", model: "gpt-5.4-mini", new: false))
        #expect(r2.rawText == "{\"done\":\"step2\"}")

        let reqs = try await server.requests()
        #expect(reqs[0].containsText("\"reasoning_effort\":\"low\""))
        #expect(!reqs[0].containsText("\"temperature\""))
        // Second turn MUST include Turn 1's user + assistant messages in history!
        #expect(reqs[1].containsText("First turn"))
        #expect(reqs[1].containsText("step1"))
        #expect(reqs[1].containsText("Second turn"))
    }

    @Test func anthropicByokEnablesEphemeralPromptCachingAndStreamsThinking() async throws {
        let sse = "event: content_block_delta\n"
            + "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"plan\"}}\n\n"
            + "event: content_block_delta\n"
            + "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"{\\\"done\\\":\\\"ok\\\"}\"}}\n\n"
        let server = try MockHTTP([MockHTTP.ok("text/event-stream", sse)])
        let r = try await WarmByokClient().sendTurn(
            .anthropicByok, byok: config("sk-ant-test", server.base),
            req: turn("Check canvas", system: "SYS_CACHED", images: [ChatImage(mimeType: "image/jpeg", base64Data: "XYZ")],
                      model: "claude-sonnet-5-6"))
        #expect(r.thoughts == "plan")
        #expect(r.rawText == "{\"done\":\"ok\"}")

        let reqs = try await server.requests()
        #expect(reqs[0].containsText("\"cache_control\":{\"type\":\"ephemeral\"}"))
        #expect(reqs[0].containsText("\"max_tokens\":16000"))
        // The effort setting reaches Claude, and its thinking is asked for in readable form.
        #expect(reqs[0].containsText("\"output_config\":{\"effort\":\"low\"}"))
        #expect(reqs[0].containsText("\"display\":\"summarized\""))
        #expect(reqs[0].containsText("\"data\":\"XYZ\""))
        #expect(reqs[0].startsWith("POST /v1/messages HTTP/1.1"))
    }

    @Test func claudeTuningIsSentOnlyToModelsThatTakeIt() {
        let current = claudeTuning(model: "claude-haiku-5-5", effort: .xhigh, showThinking: true)
        #expect(current["output_config"] == ["effort": "xhigh"])
        #expect(current["thinking"] == ["type": "adaptive", "display": "summarized"])
        #expect(claudeTuning(model: "claude-opus-5-6", effort: .medium, showThinking: false)["thinking"] == ["type": "adaptive"])
        // The 4.6 models have no `xhigh` and already return readable thinking.
        let older = claudeTuning(model: "Claude-Sonnet-4-6", effort: .xhigh, showThinking: true)
        #expect(older["output_config"] == ["effort": "high"])
        #expect(older["thinking"] == ["type": "adaptive"])
        // Models that reject these fields, and names this app does not know, get nothing.
        for model in ["claude-haiku-4-5", "claude-sonnet-4-5", "claude-opus-4-5", "my-proxy-model", ""] {
            #expect(claudeTuning(model: model, effort: .high, showThinking: true).isEmpty, "\(model)")
        }
    }

    @Test func anthropicCachesTheConversationSoFar() async throws {
        let reply = { (text: String) in
            "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"\(text)\"}}\n\n"
        }
        let server = try MockHTTP((1...3).map { MockHTTP.ok("text/event-stream", reply("r\($0)")) })
        let client = WarmByokClient(), cfg = config("sk-ant-test", server.base)
        for (index, prompt) in ["one", "two", "three"].enumerated() {
            _ = try await client.sendTurn(
                .anthropicByok, byok: cfg, req: turn(prompt, system: "SYS", model: "claude-haiku-5-5", new: index == 0))
        }
        let reqs = try await server.requests()
        let marker = "\"cache_control\":{\"type\":\"ephemeral\"}"
        // First turn: only the system prompt is marked. Later turns also mark the newest
        // earlier reply, and never more than that, so the limit of four markers is not reached.
        #expect(reqs[0].components(separatedBy: marker).count - 1 == 1)
        #expect(reqs[2].components(separatedBy: marker).count - 1 == 2)
        let last = try #require(reqs[2].range(of: "\"text\":\"r2\""))
        let earlier = try #require(reqs[2].range(of: "\"text\":\"r1\""))
        #expect(earlier.lowerBound < last.lowerBound)
    }

    @Test func claudeRefusalsAndStreamErrorsAreReportedNotReturnedAsEmptyReplies() async throws {
        let refusal = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\","
            + "\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":\"Not allowed.\"}}}\n\n"
        let overloaded = "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"{\"}}\n\n"
            + "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n"
        let thoughtOnly = "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hmm\"}}\n\n"
            + "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\n"
        let cases = [
            (refusal, "Claude declined this request: Not allowed."),
            (overloaded, "Claude stopped mid-reply (overloaded_error: Overloaded)"),
            (thoughtOnly, "Claude used its whole reply allowance on thinking"),
        ]
        for (sse, expected) in cases {
            let server = try MockHTTP([MockHTTP.ok("text/event-stream", sse)])
            do {
                _ = try await WarmByokClient().sendTurn(
                    .anthropicByok, byok: config("sk-ant-test", server.base), req: turn("Go", model: "claude-haiku-5-5"))
                Issue.record("expected an error containing: \(expected)")
            } catch {
                #expect(error.localizedDescription.containsText(expected), "\(error.localizedDescription)")
            }
        }
        // A reply cut off after some text is still handed on: the planner decides what to do with it.
        let partial = "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"half\"}}\n\n"
            + "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\n"
        let server = try MockHTTP([MockHTTP.ok("text/event-stream", partial)])
        let r = try await WarmByokClient().sendTurn(
            .anthropicByok, byok: config("sk-ant-test", server.base), req: turn("Go", model: "claude-haiku-5-5"))
        #expect(r.rawText == "half")
    }

    @Test func aOneShotClaudeReplyThatStartsWithThinkingStillYieldsItsText() async throws {
        let json = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"s\"},"
            + "{\"type\":\"text\",\"text\":\"ready\"}],\"stop_reason\":\"end_turn\"}"
        let server = try MockHTTP([MockHTTP.ok("application/json", json)])
        let r = try await runByokTurn(
            .anthropicByok, byok: config("sk-ant-test", server.base), req: turn("Go", model: "claude-haiku-5-5"))
        #expect(r.rawText == "ready")
        let reqs = try await server.requests()
        #expect(reqs[0].containsText("\"output_config\":{\"effort\":\"low\"}"))
    }

    @Test func geminiByokStreamsSseThoughtsAndSetsLowThinkingBudget() async throws {
        let sse = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"fast\",\"thought\":true}]}}]}\n\n"
            + "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"{\\\"done\\\":\\\"gem\\\"}\"}]}}]}\n\n"
        let server = try MockHTTP([MockHTTP.ok("text/event-stream", sse)])
        let r = try await WarmByokClient().sendTurn(
            .geminiByok, byok: config("AIza-test", server.base), req: turn("Go", system: "SYS_GEM", model: "gemini-2.5-flash"))
        #expect(r.thoughts == "fast")
        #expect(r.rawText == "{\"done\":\"gem\"}")

        let reqs = try await server.requests()
        #expect(reqs[0].containsText("streamGenerateContent?alt=sse"))
        #expect(reqs[0].containsText("\"thinkingBudget\":0"))
    }

    /// "Test API" in Settings shows errors as they are, so they must never contain the key.
    @Test func geminiErrorsDoNotContainTheApiKey() async throws {
        let key = "AIza-secret-key"
        let request = turn("Go", model: "gemini-2.5-flash")

        // The provider rejects the request.
        let server = try MockHTTP([
            Array("HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
        ])
        let cfg = config(key, server.base)
        let shown = await expectError { try await WarmByokClient().sendTurn(.geminiByok, byok: cfg, req: request) }
        let sent = try await server.requests()[0]
        #expect(shown.containsText("429"), "\(shown)")
        #expect(!shown.containsText(key), "\(shown)")
        #expect(sent.containsText("x-goog-api-key: \(key)"), "\(sent)")
        #expect(!sent.textLines()[0].containsText(key), "\(sent)")

        // The server is gone, so the connection itself fails.
        let gone = await expectError { try await WarmByokClient().sendTurn(.geminiByok, byok: cfg, req: request) }
        #expect(!gone.containsText(key), "\(gone)")
        let (diagnosis, _) = diagnoseProviderError(gone, modelLabel: "m", providerName: "Gemini", net: NetworkSnapshot())
        #expect(diagnosis == .transportError, "\(gone)")
        let test = await expectError { try await testByokConnection(.geminiByok, byok: cfg, model: "") }
        #expect(!test.containsText(key), "\(test)")
    }

    @Test func geminiConnectionTestSendsTheKeyAsAHeader() async throws {
        let server = try MockHTTP([
            MockHTTP.ok("application/json", #"{"models":[{"name":"models/gemini-2.5-flash"}]}"#),
        ])
        let status = try await testByokConnection(.geminiByok, byok: config("AIza-test", server.base), model: "")
        #expect(status.containsText("1 models visible"), "\(status)")
        let reqs = try await server.requests()
        #expect(reqs[0].startsWith("GET /v1beta/models HTTP/1.1"), "\(reqs[0])")
        #expect(reqs[0].containsText("x-goog-api-key: AIza-test"), "\(reqs[0])")
    }

    /// Network chunks can end anywhere, including inside a multi-byte UTF-8 character.
    @Test func sseKeepsCharactersSplitAcrossNetworkChunks() async throws {
        let expected = "café 日本語 🚀"
        let text = JSONValue.string(expected)
        let events: [(ProviderKind, JSONValue)] = [
            (.openAiByok, ["choices": [["delta": ["content": text]]]]),
            (.anthropicByok, ["type": "content_block_delta", "delta": ["type": "text_delta", "text": text]]),
            (.geminiByok, ["candidates": [["content": ["parts": [["text": text]]]]]]),
        ]
        for (kind, event) in events {
            // The second form has no trailing newline, so it covers the end-of-stream path.
            for sse in ["data: \(event.jsonString)\n\n", "data: \(event.jsonString)"] {
                var response = Array("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8)
                // One HTTP chunk per byte splits every multi-byte character.
                for byte in sse.utf8 { response += Array("1\r\n".utf8) + [byte] + Array("\r\n".utf8) }
                response += Array("0\r\n\r\n".utf8)
                let server = try MockHTTP([response])
                let deltas = Deltas()
                let reply = try await WarmByokClient().sendTurn(
                    kind, byok: config("test", server.base), req: turn("Go", model: "test-model"), onDelta: deltas.sink)
                _ = try await server.requests()
                #expect(reply.rawText == expected, "\(kind)")
                #expect(deltas.all.first == .text(expected))
            }
        }
    }

    @Test func byokErrorsPreserveProviderReasonForDiagnosisAndRedactKeys() async throws {
        let healthy = NetworkSnapshot(status: .healthy(rttMs: 25))
        let cases: [(ProviderKind, String, String, String, String, FailureDiagnosis, String)] = [
            (
                .openAiByok, "OpenAI", "429 Too Many Requests",
                #"{"error":{"message":"You exceeded your current quota, please check your plan.","type":"insufficient_quota","code":"insufficient_quota"}}"#,
                "sk-secret-openai", .quotaExceeded, "quota reached"
            ),
            (
                .anthropicByok, "Anthropic", "400 Bad Request",
                #"{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the Anthropic API."}}"#,
                "sk-ant-secret", .quotaExceeded, "quota reached"
            ),
            (
                .geminiByok, "Gemini", "400 Bad Request",
                #"[{"error":{"code":400,"message":"API key not valid. Please pass a valid API key. (AIza-secret-echo)","status":"INVALID_ARGUMENT"}}]"#,
                "AIza-secret-echo", .authRequired, "Settings"
            ),
        ]
        for (kind, provider, status, body, secret, expectedDiagnosis, hint) in cases {
            let server = try MockHTTP([MockHTTP.reply(status, "application/json", body)])
            let cfg = config(secret, server.base)
            let shown = await expectError {
                try await WarmByokClient().sendTurn(kind, byok: cfg, req: turn("Go", model: "test-model"))
            }
            _ = try await server.requests()
            #expect(!shown.containsText(secret), "secret leaked for \(provider): \(shown)")
            let (diagnosis, msg) = diagnoseProviderError(
                shown, modelLabel: "test-model", providerName: provider, net: healthy)
            #expect(diagnosis == expectedDiagnosis, "wrong diagnosis for \(provider) raw=\(shown) msg=\(msg)")
            #expect(msg.containsText(hint), "unexpected msg for \(provider): \(msg) (raw=\(shown))")
        }
    }

    @Test func redactsApiKeysFromErrorBodies() {
        let key = "AIzaSy-secret-key-1234"
        let clean = redactSecret("Upstream rejected key \(key) in request", key)
        #expect(!clean.containsText(key))
        #expect(clean.containsText("[REDACTED]"))
    }

    /// The connect limit must not count the time the model takes to answer.
    @Test func slowRepliesAreNotConnectTimeouts() async throws {
        let server = try MockHTTP([MockHTTP.ok("application/json", "{}")], delay: 0.8)
        let http = HTTPClient(timeout: 10, connectTimeout: .milliseconds(300))
        #expect(try await http.send(server.base, headers: [:], body: ["a": 1]).isSuccess)

        let slow = try MockHTTP([MockHTTP.ok("application/json", "{}")], delay: 1.5)
        let shown = await expectError { try await HTTPClient(timeout: 0.5).send(slow.base, headers: [:], body: ["a": 1]) }
        #expect(shown.containsText("operation timed out"), "\(shown)")
    }
    @Test func cancelEndsARequestAtOnce() async throws {
        let server = try MockHTTP([MockHTTP.ok("application/json", "{}")], delay: 3)
        let client = WarmByokClient()
        let cfg = config("k", server.base)
        let started = ContinuousClock.now
        let request = Task { try await client.sendTurn(.openAiByok, byok: cfg, req: turn("Go", model: "m")) }
        try await Task.sleep(for: .milliseconds(200))
        client.cancelInflight()
        await #expect(throws: EvaError("BYOK request cancelled")) { try await request.value }
        #expect(started.elapsedMs < 2000)
    }
}
