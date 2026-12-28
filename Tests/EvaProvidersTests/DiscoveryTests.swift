import EvaCore
import Foundation
import Testing
@testable import EvaProviders

@Suite struct DiscoveryTests {
    @Test func findsExecutablesOnlyAndGivesLaunchersAFullPath() throws {
        let dir = try tempDir("eva-bin")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "opencode")
        try Data("#!/bin/sh\n".utf8).write(to: file)
        #expect(!isUsableCandidate(file.path))
        #expect(!isUsableCandidate(dir.path))
        #expect(isUsableCandidate(try #require(Bundle.main.executablePath)))
        #expect(try #require(cleanProviderEnv()["PATH"]).split(separator: ":").contains("/opt/homebrew/bin"))
    }

    @Test func installDirsIncludesAntigravityBin() {
        guard let home = Paths.homeDir() else { return }
        #expect(installDirs().contains(home.appending(path: ".gemini/bin").path))
    }

    @Test func groupsAntigravityVariantsIntoCleanBaseModelsWithExactEfforts() {
        let models = parseAcpSessionModels([
            "models": [
                "availableModels": [
                    ["modelId": "gemini-helium-low", "name": "Gemini Helium (Low)"],
                    ["modelId": "gemini-helium-high", "name": "Gemini Helium (High)"],
                    ["modelId": "gemini-4-carbon-medium", "name": "Gemini Carbon (Medium)"],
                    ["modelId": "gemini-pro-orchestrator-neon", "name": "Orchestrator (Neon)"],
                ],
            ],
            "configOptions": [
                [
                    "id": "model",
                    "category": "model",
                    "options": [
                        ["value": "gemini-helium", "name": "Gemini Helium"],
                        ["value": "gemini-4-carbon", "name": "Gemini Carbon"],
                        ["value": "gemini-pro-orchestrator-neon", "name": "Orchestrator (Neon)"],
                    ],
                ],
            ],
        ])
        #expect(models.count == 3)
        #expect(models[0].id == "gemini-helium")
        #expect(models[0].name == "Gemini Helium")
        #expect(models[0].supportedEfforts == ["low", "high"])
        #expect(models[1].id == "gemini-4-carbon")
        #expect(models[1].supportedEfforts == ["medium"])
        #expect(models[2].supportedEfforts.isEmpty)
    }

    @Test func prioritizesOpencodeUserRecentAndConnectedModelsAboveFreeTier() throws {
        let dir = try tempDir("eva-oc-pref")
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = dir.appending(path: ".local/state/opencode")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data(#"{"favorite":[],"recent":[{"providerID":"opencode-go","modelID":"gpt-6-luna"}]}"#.utf8)
            .write(to: state.appending(path: "model.json"))

        let preferred = readOpencodePreferredModels(from: dir)
        #expect(preferred == ["opencode-go/gpt-6-luna"])

        let sorted = prioritizeOpencodeModels([
            ModelInfo(id: "opencode/big-pickle", name: "Big Pickle"),
            ModelInfo(id: "opencode/deepseek-v4.1-flash-free", name: "Free"),
            ModelInfo(id: "opencode-go/kimi-k3", name: "Kimi"),
            ModelInfo(id: "opencode-go/gpt-6-luna", name: "Luna"),
        ], preferred: preferred)
        #expect(sorted[0].id == "opencode-go/gpt-6-luna")
        #expect(sorted[1].id == "opencode-go/kimi-k3")
        #expect(sorted[2].id == "opencode/big-pickle")
        #expect(
            cleanProviderEnv()["OPENCODE_CONFIG_CONTENT"] == nil,
            "OPENCODE_CONFIG_CONTENT triggers false OpenCode free-limit errors")
    }

    /// Account discovery.
    @Test func antigravityIdentityUpdatesWithoutRestarting() async throws {
        let dir = try tempDir("eva-login")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = dir.appending(path: "agy")
        for email in ["first@example.test", nil, "second@example.test"] {
            try writeExecutable(cli, email.map { "#!/bin/sh\necho 'Signed in as \($0) (Google OAuth).' >&2\n" }
                ?? "#!/bin/sh\necho Signed out\nexit 1\n")
            let info = try #require(await loginInfo(.antigravity, path: cli, id: nil))
            #expect(info == (email != nil, email))
        }
        try writeExecutable(cli, "#!/bin/sh\nexit 7\n")
        #expect(await signedIn(.codex, path: cli, id: nil) == nil)
        #expect(await signedIn(.pi, path: cli, id: nil) == nil)
    }
    @Test func accountsGetTheirOwnFolderAndNoInheritedKeys() throws {
        let dir = try tempDir("eva-accounts")
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let env = try accountEnv(.antigravity, id: id, accounts: dir)
        #expect(env["GEMINI_HOME"] == dir.appending(path: "antigravity/\(id.hyphenated)").path)
        #expect(env["AGY_ACP_FORCE_FILE_STORAGE"] == "1")
        #expect(env["GEMINI_API_KEY"] == nil)
        #expect(FileManager.default.fileExists(atPath: env["GEMINI_HOME"] ?? ""))
        #expect(throws: EvaError.self) { try accountEnv(.pi, id: id, accounts: dir) }
    }
    @Test func providerStatusKeepsItsJSONForm() throws {
        let status = ProviderStatus(
            kind: .openCode, id: "opencode", label: "OpenCode", shortLabel: "OpenCode", command: "opencode",
            executablePath: nil, installed: false, signedIn: nil, accountEmail: "a@b.c", loginCommand: "x",
            transport: "acp", supportsEffort: false, effortLevels: [], supportsVision: true,
            models: [ModelInfo(id: "m", name: "M")], source: "presets")
        #expect(try JSONValue(encoding: status) == [
            "kind": "open-code", "id": "opencode", "label": "OpenCode", "short_label": "OpenCode",
            "command": "opencode", "executable_path": nil, "installed": false, "signed_in": nil, "login_command": "x",
            "protocol": "acp", "supports_effort": false, "effort_levels": [], "supports_vision": true,
            "models": [["id": "m", "name": "M", "description": "", "supported_efforts": []]], "source": "presets",
        ])
        #expect(try JSONValue(encoding: status).decode(ProviderStatus.self).accountEmail == nil)
    }
    @Test func liveModelProbesSpeakBothProtocols() async throws {
        let dir = try tempDir("eva-probe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = try pythonCli(dir, """
            import sys, json
            for line in sys.stdin:
                m = json.loads(line)
                r = {}
                if m["method"] == "session/new":
                    r = {"sessionId": "s", "models": {"availableModels": [{"modelId": "a-low", "name": "A (Low)"}, {"modelId": "a-high"}]}}
                if m["method"] == "model/list":
                    r = {"data": [{"model": "gpt", "displayName": "GPT", "supportedReasoningEfforts": [{"reasoningEffort": "low"}, {"reasoningEffort": "minimal"}]}, {}]}
                print("log line\\n" + json.dumps({"id": m["id"], "result": r}), flush=True)
            """)
        let env = ProcessInfo.processInfo.environment
        #expect(await probeAcpModels(.antigravity, exe: cli, env: env)
            == [ModelInfo(id: "a", name: "A", supportedEfforts: ["low", "high"])])
        #expect(await probeCodexModels(exe: cli, env: env)
            == [ModelInfo(id: "gpt", name: "GPT", supportedEfforts: ["low"])])
    }
}
