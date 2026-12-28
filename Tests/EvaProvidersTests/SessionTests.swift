import EvaCore
import Foundation
import Testing
@testable import EvaProviders

@Suite struct ClaudeTests {
    @Test func buildsStreamJsonArgsAndMultimodalUserMessages() {
        let args = buildClaudeStreamArgs("claude-sonnet-5-6", .xhigh)
        for arg in ["--input-format", "--strict-mcp-config", "--disable-slash-commands", "xhigh", "claude-sonnet-5-6"] {
            #expect(args.contains(arg))
        }
        let msg = buildClaudeUserMessage("Click Send", [ChatImage(mimeType: "image/jpeg", base64Data: "abc123")])
        #expect(msg["type"] == "user")
        #expect(msg.at("message", "role") == "user")
        #expect(msg.at("message", "content", "0", "type") == "image")
        #expect(msg.at("message", "content", "0", "source", "media_type") == "image/jpeg")
        #expect(msg.at("message", "content", "0", "source", "data") == "abc123")
        #expect(msg.at("message", "content", "1", "type") == "text")
        #expect(msg.at("message", "content", "1", "text") == "Click Send")
    }

    /// A mock Python script speaks Claude Code's exact stream-json NDJSON protocol.
    @Test func persistentWarmClaudeReusesProcessStreamsDeltasAndCachesSystemPrompt() async throws {
        let dir = try tempDir("eva-mock-claude")
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = WarmClaudeClient(testExe: try pythonCli(dir, """
            import sys, json, os
            turn = 0
            for line in sys.stdin:
                line = line.strip()
                if not line:
                    continue
                msg = json.loads(line)
                turn += 1
                blocks = msg["message"]["content"]
                has_img = any(b.get("type") == "image" for b in blocks)
                txt = next((b.get("text", "") for b in blocks if b.get("type") == "text"), "")
                has_sys = "SYS_CONTRACT" in txt
                print(json.dumps({"type":"stream_event","event":{"delta":{"type":"thinking_delta","thinking":f"t{turn}"}}}), flush=True)
                out = json.dumps({"done": f"pid={os.getpid()} turn={turn} img={has_img} sys={has_sys}"})
                print(json.dumps({"type":"stream_event","event":{"delta":{"type":"text_delta","text":out}}}), flush=True)
                print(json.dumps({"type":"result","is_error":False,"result":out}), flush=True)
            """))
        let deltas = Deltas()

        // Turn 1: sends SYS_CONTRACT + image
        let r1 = try await client.sendTurn(
            turn("Step 1", system: "SYS_CONTRACT", images: [ChatImage(mimeType: "image/jpeg", base64Data: "AAAA")],
                 model: "claude-sonnet-5-6"), onDelta: deltas.sink)
        #expect(r1.rawText.containsText("turn=1"), "r1=\(r1.rawText)")
        #expect(r1.rawText.containsText("img=True"), "r1=\(r1.rawText)")
        #expect(r1.rawText.containsText("sys=True"), "r1=\(r1.rawText)")
        #expect(r1.thoughts == "t1")

        // Turn 2: reuses the EXACT SAME warm process (turn=2, same PID!) and skips re-sending SYS_CONTRACT!
        let r2 = try await client.sendTurn(
            turn("Step 2", system: "SYS_CONTRACT", model: "claude-sonnet-5-6", new: false), onDelta: deltas.sink)
        #expect(r2.rawText.containsText("turn=2"), "r2=\(r2.rawText)")
        #expect(r2.rawText.containsText("img=False"), "r2=\(r2.rawText)")
        #expect(r2.rawText.containsText("sys=False"), "r2=\(r2.rawText)")
        #expect(r2.thoughts == "t2")

        // Verify live deltas streamed through the channel
        #expect(deltas.all.contains(.thought("t1")))

        await client.shutdown()
        let pid = try #require(r2.rawText.splitOnce("pid=")?.1.splitWhitespace().first.flatMap { Int32($0) })
        #expect(try await waitUntilGone(pid))
    }

    /// Correcting the user's request mid-turn kills the process that holds the conversation.
    @Test func aCancelledTurnDoesNotLoseTheEarlierSteps() async throws {
        let dir = try tempDir("eva-mock-claude")
        defer { try? FileManager.default.removeItem(at: dir) }
        // Replies with everything it was sent, except to a prompt containing HANG.
        let client = WarmClaudeClient(testExe: try pythonCli(dir, """
            import sys, json
            for line in sys.stdin:
                text = json.loads(line)["message"]["content"][-1]["text"]
                print(json.dumps({"type":"stream_event","event":{"delta":{"type":"thinking_delta","thinking":"received"}}}), flush=True)
                if "HANG" not in text.split("CURRENT:")[-1]:
                    print(json.dumps({"type":"result","is_error":False,"result":"REPLY<" + text + ">"}), flush=True)
            """))
        @Sendable func request(_ prompt: String, _ new: Bool) -> TurnRequest {
            turn("CURRENT:\(prompt)", system: "SYS_CONTRACT", model: "claude-sonnet-5-6", new: new)
        }
        _ = try await client.sendTurn(request("open mail", true))

        // The user corrects the request while Claude is still working on it.
        let deltas = Deltas()
        let interrupted = Task { try await client.sendTurn(request("HANG write to Bob", false), onDelta: deltas.sink) }
        try await deltas.first.value()
        interrupted.cancel()
        await #expect(throws: CancellationError.self) { try await interrupted.value }
        client.cancelActiveTurn()

        var r = try await client.sendTurn(request("write to Ann", false)).rawText
        #expect(r.containsText("SYS_CONTRACT"), "\(r)")
        #expect(r.containsText("open mail") && r.containsText("REPLY<"), "\(r)")
        #expect(r.containsText("write to Bob"), "\(r)")
        #expect(r.endsWith("CURRENT:write to Ann>"), "\(r)")

        // The new process now knows the earlier steps, so they are sent only once.
        r = try await client.sendTurn(request("send it", false)).rawText
        #expect(r == "REPLY<CURRENT:send it>")

        // A new session starts without them.
        client.cancelActiveTurn()
        r = try await client.sendTurn(request("open maps", true)).rawText
        #expect(!r.containsText("mail") && !r.containsText("Ann"), "\(r)")
        await client.shutdown()
    }
}

@Suite struct CodexTests {
    @Test func buildsCompactBaseInstructionsAndImageDetailTiers() {
        let base = codexBaseInstructions("SYS")
        #expect(base.containsText("Never invoke built-in shell"))
        #expect(base.endsWith("SYS"))

        let small = ChatImage(mimeType: "image/jpeg", base64Data: String(repeating: "A", count: 12_000))
        let big = ChatImage(mimeType: "image/jpeg", base64Data: String(repeating: "B", count: 36_000))
        let items = buildTurnInputs("Click Send", [small, big])
        #expect(items.count == 3)
        #expect(items[0]["type"] == "image")
        #expect(items[0]["detail"] == "low")
        #expect(items[1]["detail"] == "high")
        #expect(items[2]["type"] == "text")
        #expect(items[2]["text"] == "Click Send")
    }

    @Test func disablesReasoningSummaryOnLowForMinLatencyAndDeclinesApprovals() {
        #expect(codexReasoningSummary(.low) == "none")
        #expect(codexReasoningSummary(.medium) == "concise")
        let reply = buildServerRequestReply(7, "item/commandExecution/requestApproval")
        #expect(reply["id"] == 7)
        #expect(reply.at("result", "decision") == "decline")
    }

    /// The mock refuses the fast flags, asks for an approval, and never ends a HANG turn.
    @Test func warmThreadStreamsDeclinesApprovalsAndSurvivesCancel() async throws {
        let dir = try tempDir("eva-mock-codex")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = try pythonCli(dir, """
            import sys, json
            if "--disable" in sys.argv: sys.exit(2)
            threads = 0; turns = 0; approval = None
            def out(m): print(json.dumps(m), flush=True)
            for line in sys.stdin:
                m = json.loads(line); p = m.get("params", {})
                if m.get("id") == "ask": approval = m["result"]["decision"]; m = held; p = m["params"]
                if m["method"] == "thread/start":
                    threads += 1; out({"id": m["id"], "result": {"thread": {"id": f"th{threads}"}}}); continue
                if m["method"] != "turn/start": out({"id": m["id"], "result": {}}); continue
                if approval is None: held = m; out({"id": "ask", "method": "execCommandApproval", "params": {}}); continue
                turns += 1; t = p["threadId"]; tid = f"tu{turns}"; text = p["input"][-1]["text"]
                out({"id": m["id"], "result": {"turn": {"id": tid}}})
                out({"method": "item/reasoning/textDelta", "params": {"threadId": t, "delta": "hm"}})
                if "HANG" in text: continue
                out({"method": "item/agentMessage/delta", "params": {"threadId": "other", "delta": "NOISE"}})
                out({"method": "item/agentMessage/delta", "params": {"threadId": t, "delta": f"{t}|{approval}|{text}|{p['model']}"}})
                out({"method": "turn/completed", "params": {"threadId": t, "turn": {"id": tid, "status": "completed", "error": None}}})
            """)
        let client = try await WarmCodexClient.connect(exe: cli, env: ProcessInfo.processInfo.environment)
        let r1 = try await client.sendTurn(turn("one", system: "S", model: "default"))
        #expect(r1.rawText == "th1|denied|one|gpt-6-luna")
        #expect(r1.thoughts == "hm")
        let r2 = try await client.sendTurn(turn("two", system: "S2", model: "", new: false))
        #expect(r2.rawText == "th1|denied|S2\n\ntwo|gpt-6-luna")

        try await client.prewarmSession(model: "", effort: .low, systemPrompt: "S2")
        let deltas = Deltas()
        let hanging = Task { try await client.sendTurn(turn("HANG", system: "S2", model: "", new: false), onDelta: deltas.sink) }
        try await deltas.first.value()
        hanging.cancel()
        await #expect(throws: CancellationError.self) { try await hanging.value }
        client.cancelActiveTurn()
        let r3 = try await client.sendTurn(turn("three", system: "S2", model: "", new: false))
        #expect(r3.rawText == "th2|denied|three|gpt-6-luna")

        await client.shutdown()
        #expect(!client.isAlive)
        _ = await expectError { try await client.sendTurn(turn("four", model: "")) }
    }
}
@Suite struct AcpTests {
    private func mock(_ dir: URL) throws -> URL {
        try pythonCli(dir, """
            import sys, json
            n = 0; log = []; hung = None
            def out(m): print(json.dumps({"jsonrpc": "2.0", **m}), flush=True)
            def chunk(s, kind, text): out({"method": "session/update", "params": {"sessionId": s, "update": {"sessionUpdate": kind, "content": {"type": "text", "text": text}}}})
            for line in sys.stdin:
                m = json.loads(line); p = m.get("params", {}); method = m.get("method")
                if method is None: log.append(m["result"]["outcome"].get("optionId", "cancelled")); continue
                if method == "session/cancel":
                    log.append("cancel " + p["sessionId"]); continue
                r = {}
                if method == "session/new": n += 1; r = {"sessionId": f"s{n}"}
                if method in ("session/set_model", "session/set_config_option"):
                    log.append(p.get("modelId") or p["configId"] + "=" + p["value"])
                    if p.get("modelId") == "bad-low": out({"id": m["id"], "error": {"message": "nope", "data": {"errorName": "E1"}}}); continue
                if method == "session/prompt":
                    s = p["sessionId"]; text = p["prompt"][0]["text"]
                    chunk(s, "agent_thought_chunk", "hm")
                    if "EXIT" in text: sys.exit(0)
                    if "HANG" in text: continue
                    out({"id": 99, "method": "session/request_permission", "params": {"options": [{"kind": "allow_once", "optionId": "y"}, {"kind": "reject_once", "optionId": "n"}]}})
                    if "BUSY" in text and "busy" not in log: log.append("busy"); out({"id": m["id"], "error": {"message": "Prompt already running"}}); continue
                    chunk("other", "agent_message_chunk", "NOISE")
                    chunk(s, "agent_message_chunk", s + "|" + text + "|" + ",".join(log))
                    log.clear()
                out({"id": m["id"], "result": r})
            """)
    }

    @Test func reusesSessionsAppliesModelsAndRecovers() async throws {
        let dir = try tempDir("eva-mock-acp")
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await WarmAcpClient.connect(.antigravity, exe: mock(dir), env: ProcessInfo.processInfo.environment)
        let r1 = try await client.sendTurn(turn("one", system: "S", model: "gemini-helium"))
        #expect(r1.rawText == "s1|S\n\none|gemini-helium-low,thought_level=low")
        #expect(r1.thoughts == "hm")
        // The permission request of turn 1 was refused, and the session is reused as it is.
        let r2 = try await client.sendTurn(turn("BUSY two", model: "gemini-helium", new: false))
        #expect(r2.rawText.startsWith("s1|BUSY two|n"), "\(r2.rawText)")

        try await client.prewarmSession(model: "gemini-helium", effort: .low, systemPrompt: "S")
        #expect(try await client.runSidecarPrompt(model: "bad", effort: .low, systemPrompt: "", prompt: "side")
            .startsWith("s3|side|"))
        let deltas = Deltas()
        let hanging = Task { try await client.sendTurn(turn("HANG", model: "gemini-helium", new: false), onDelta: deltas.sink) }
        try await deltas.first.value()
        hanging.cancel()
        await #expect(throws: CancellationError.self) { try await hanging.value }
        client.cancelActiveTurn()
        // The next turn takes the standby session at once.
        let r3 = try await client.sendTurn(turn("three", system: "S", model: "gemini-helium", new: false))
        #expect(r3.rawText.startsWith("s2|S\n\nthree|"), "\(r3.rawText)")
        #expect(r3.rawText.containsText("cancel s1"), "\(r3.rawText)")

        let shown = await expectError { try await client.sendTurn(turn("EXIT", model: "gemini-helium", new: false)) }
        #expect(shown.containsText("ACP process exited"), "\(shown)")
        #expect(!client.isAlive)
    }

    @Test func infersEffortFromModelNames() {
        #expect(inferEffort("gemini-4-neon-xhigh") == .xhigh)
        #expect(inferEffort("Gemini Neon (High)") == .high)
        #expect(inferEffort("gemini-helium") == nil)
        #expect(stripEffortSuffix("gemini-4-neon-medium") == "gemini-4-neon")
        #expect(stripEffortSuffix("gemini-4-neon-xhigh") == "gemini-4-neon")
    }
}
@Suite struct ChildProcessTests {
    private let env = ProcessInfo.processInfo.environment

    @Test func oneShotRunnersReadTheirOutputAndReportFailures() async throws {
        let dir = try tempDir("eva-mock-cli")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = dir.appending(path: "cli")
        func run(_ kind: ProviderKind, _ script: String, options: CliTurnOptions = .init()) async throws -> String {
            try writeExecutable(cli, "#!/bin/sh\n\(script)\n")
            return try await runCliTurn(
                kind, exe: cli, env: env, req: turn("P", system: "S", model: "m"), onDelta: nil, options: options).rawText
        }
        #expect(try await run(.pi, #"echo "$@"; cat"#) == "--print --no-tools --thinking low --model m\nS\n\nP\n")
        #expect(try await run(.codex, "cat").endsWith("Do not call CLI tools.\nS\n\nP\n"))
        #expect(try await run(.openCode, #"echo '{"type":"text","part":{"text":"hi"}}'"#) == "hi")
        #expect(try await run(.claude, #"echo '{"type":"result","result":"r"}'"#) == "r")
        let grok = #"while [ $# -gt 0 ]; do [ "$1" = --prompt-file ] && cat "$2"; [ "$1" = --resume ] && echo "|$2"; shift; done"#
        #expect(try await run(.grok, grok, options: .init(resumeSession: ("id", true))) == "P|id\n")
        await #expect(throws: EvaError("bad")) {
            try await run(.openCode, #"echo '{"type":"error","error":{"message":"bad"}}'; sleep 30"#)
        }
        await #expect(throws: EvaError("Pi exited with exit status: 3. Check sign-in under Settings → Providers.")) {
            try await run(.pi, "cat >/dev/null; exit 3")
        }
    }

    @Test func stopKillsARunningCli() async throws {
        let dir = try tempDir("eva-mock-cli")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = dir.appending(path: "cli")
        let pidFile = dir.appending(path: "pid")
        try writeExecutable(cli, "#!/bin/sh\ncat >/dev/null\necho $$ > '\(pidFile.path)'\nexec sleep 30\n")
        for viaTask in [false, true] {
            try? FileManager.default.removeItem(at: pidFile)
            let cancel = Notify()
            let env = env
            let running = Task {
                try await runCliTurn(
                    .pi, exe: cli, env: env, req: turn("P", model: ""), onDelta: nil, options: .init(cancel: cancel))
            }
            var pid: Int32?
            for _ in 0..<200 where pid == nil {
                try await Task.sleep(for: .milliseconds(20))
                pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0.trimmed()) }
            }
            viaTask ? running.cancel() : cancel.notifyWaiters()
            let shown = await expectError { try await running.value }
            #expect(viaTask || shown.containsText("Pi turn cancelled"), "\(shown)")
            #expect(try await waitUntilGone(try #require(pid)))
        }
    }

    @Test func releasingAProcessKillsIt() async throws {
        let pid = Promise<Int32>()
        var child: ChildProcess? = try ChildProcess(
            exe: URL(filePath: "/bin/sh"), args: ["-c", "echo $$; exec sleep 30"], env: nil,
            cwd: FileManager.default.temporaryDirectory,
            onLine: { line, _ in pid.resolve(.success(Int32(line) ?? 0)) })
        let id = try await pid.value()
        #expect(child?.isAlive == true)
        child = nil
        #expect(try await waitUntilGone(id))
    }

    /// A screenshot is far larger than a pipe buffer.
    @Test func largeInputPassesAndAStuckChildDoesNotBlock() async throws {
        let count = Promise<String>()
        let reader = try ChildProcess(
            exe: URL(filePath: "/usr/bin/wc"), args: ["-c"], env: nil, cwd: FileManager.default.temporaryDirectory,
            onLine: { line, _ in count.resolve(.success(line.trimmed())) })
        let text = String(repeating: "x", count: 3_000_000)
        try await reader.write(text)
        reader.closeInput()
        #expect(try await count.value() == "3000000")
        #expect(try await reader.exit.value() == .code(0))

        let stuck = try ChildProcess(
            exe: URL(filePath: "/bin/sleep"), args: ["30"], env: nil, cwd: FileManager.default.temporaryDirectory,
            onLine: { _, _ in })
        #expect(try await withTimeout(.milliseconds(200)) { try await stuck.write(text) } == nil)
        await stuck.shutdown()
        #expect(try await stuck.exit.value() == .signal(SIGKILL))
        await #expect(throws: EvaError("Broken pipe (os error 32)")) { try await stuck.write("x") }
    }
}
