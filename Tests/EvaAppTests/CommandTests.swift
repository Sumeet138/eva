import EvaCore
import EvaProviders
import Foundation
import Testing
@testable import EvaApp

private func parse(_ line: String...) throws -> Command { try Command.parse(line) }

private func message(_ line: String...) -> String {
    do {
        _ = try Command.parse(line)
        return ""
    } catch { return error.localizedDescription }
}

@Suite struct CommandTests {
    @Test func theNotchAppIsTheDefault() throws {
        #expect(try parse() == .gui(background: false))
        #expect(try parse("gui") == .gui(background: false))
        #expect(try parse("gui", "--background") == .gui(background: true))
        #expect(try parse("-psn_0_12345") == .gui(background: false))
    }

    @Test func runTakesItsOptionsInAnyOrder() throws {
        #expect(try parse("run", "open Notes") == .run(RunOptions(goal: "open Notes")))
        let all = RunOptions(
            goal: "open Notes", provider: .anthropicByok, model: "claude-haiku-5-5", effort: .xhigh, noCursor: true,
            steerAfter: "and write hi", steerDelayMs: 300, traceOut: "/tmp/t.md")
        #expect(try parse(
            "run", "--provider", "anthropic", "open Notes", "--model=claude-haiku-5-5", "--effort", "xhigh", "--no-cursor",
            "--steer-after", "and write hi", "--steer-delay-ms", "300", "--trace-out", "/tmp/t.md") == .run(all))
        #expect(try parse("run", "--", "--odd goal") == .run(RunOptions(goal: "--odd goal")))
        #expect(RunOptions(goal: "").steerDelayMs == 1200)
    }

    @Test func runExplainsMistakes() {
        #expect(message("run").contains("eva run"))
        #expect(message("run", " ").contains("eva run"))
        #expect(message("run", "open", "Notes").contains("in quotes"))
        #expect(message("run", "x", "--provider", "nope").contains("Unknown provider 'nope'"))
        #expect(message("run", "x", "--effort", "huge").contains("Unknown effort 'huge'"))
        #expect(message("run", "x", "--model") == "--model needs a value")
        #expect(message("run", "x", "--model", "--no-cursor") == "--model needs a value")
        #expect(message("run", "x", "--model", "a", "--model", "b").contains("more than once"))
        #expect(message("run", "x", "--steer-delay-ms", "-5").contains("whole number"))
        #expect(message("run", "x", "--fast").contains("Unknown option '--fast'"))
    }

    @Test func theChecks() throws {
        #expect(try parse("uia-dump") == .uiaDump(maxNodes: 60))
        #expect(try parse("uia-dump", "--max-nodes", "9") == .uiaDump(maxNodes: 9))
        #expect(try parse("providers") == .providers(discover: false))
        #expect(try parse("providers", "--discover") == .providers(discover: true))
        #expect(try parse("test-stt") == .testStt(wav: nil))
        #expect(try parse("test-stt", "--wav", "a.wav") == .testStt(wav: "a.wav"))
        #expect(try parse("test-mic") == .testMic(ms: 1500))
        #expect(try parse("test-mic", "--ms", "400") == .testMic(ms: 400))
        #expect(try parse("net-check") == .netCheck)
        #expect(try parse("uia-helper") == .uiaHelper)
        #expect(try parse("notch-demo") == .notchDemo)
        #expect(try parse("set-api-key") == .setApiKey)
        #expect(try parse("test-api") == .testApi)
    }

    @Test func connectAndReleaseCommands() throws {
        #expect(try parse("connect") == .connect(client: "all", dryRun: false))
        #expect(try parse("connect", "codex", "--dry-run") == .connect(client: "codex", dryRun: true))
        #expect(try parse("release-keygen", "--out", "k") == .releaseKeygen(out: "k"))
        #expect(message("release-keygen") == "--out is required")
        #expect(try parse("sign-release", "--key", "k", "--tag", "v3.0.0", "--file", "f")
            == .signRelease(key: "k", tag: "v3.0.0", file: "f", out: nil))
        #expect(try parse("sign-release", "--key", "k", "--tag", "v3.0.0", "--file", "f", "--out", "o")
            == .signRelease(key: "k", tag: "v3.0.0", file: "f", out: "o"))
        #expect(message("sign-release", "--key", "k", "--file", "f") == "--tag is required")
    }

    @Test func helpVersionAndTheRest() throws {
        for help in [["--help"], ["-h"], ["help"], ["run", "--help"]] { #expect(try Command.parse(help) == .help) }
        #expect(try parse("--version") == .version)
        for name in ["test-suite", "arena", "sandbox-window", "mcp", "snap"] {
            #expect(try parse(name, "--anything", "x") == .unavailable(name))
            #expect(Command.helpText.contains(name))
        }
        for name in ["gui", "run", "uia-dump", "providers", "net-check", "test-mic", "test-stt", "connect",
                     "set-api-key", "test-api", "notch-demo", "release-keygen", "sign-release", "uia-helper"] {
            #expect(Command.helpText.contains("\n  \(name)"), "\(name)")
        }
        #expect(message("dance") == "Unknown command 'dance'")
        #expect(message("gui", "now").contains("Unexpected argument 'now'"))
    }

    @Test func steeringFromTheCommandLine() {
        #expect(steeredGoal("open Notes ", " and write hi") == "open Notes and write hi")
        #expect(steeredGoal("open Notes", "Open notes and write hi") == "Open notes and write hi")
        var options = RunOptions(goal: "open Notes")
        #expect(firstEvent(options).source == .textFinal && firstEvent(options).wordCount == 2)
        options.steerAfter = "now"
        let partial = firstEvent(options)
        #expect(partial.source == .voicePartial && !partial.isFinal && partial.session == 1 && partial.utterance == 1)
    }

    @Test func readsPcmWavFiles() throws {
        func wav(bits: UInt16 = 16, rate: UInt32 = 16_000, samples: Int = 1600) -> Data {
            func le<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
            let pcm = Data(repeating: 0x10, count: samples * 2)
            var data = Data("RIFF".utf8) + le(UInt32(0)) + Data("WAVE".utf8)
            data += Data("LIST".utf8) + le(UInt32(3)) + Data([1, 2, 3, 0]) // odd sizes are padded
            data += Data("fmt ".utf8) + le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1)) + le(rate) + le(rate * 2)
            data += le(UInt16(2)) + le(bits)
            return data + Data("data".utf8) + le(UInt32(pcm.count)) + pcm
        }
        let audio = try loadPcm16Wav(wav())
        #expect(audio.sampleRate == 16_000 && audio.channels == 1 && abs(audio.samples.count - 1600) <= 32)
        #expect(abs((try loadPcm16Wav(wav(rate: 48_000, samples: 4800))).samples.count - 1600) <= 32)
        #expect(throws: EvaError.self) { try loadPcm16Wav(wav(bits: 24)) }
        #expect(throws: EvaError.self) { try loadPcm16Wav(Data("not audio".utf8)) }
    }
}

@Suite struct ProviderChoiceTests {
    private func config(_ change: (inout AppConfig) -> Void = { _ in }) -> AppConfig {
        var config = AppConfig()
        change(&config)
        return config
    }

    @Test func theAnthropicKeyStandsInForAMissingProvider() {
        let saved = config { $0.byok.anthropicApiKey = "key" }
        let used = ProviderChoice.effective(saved) { _ in false }
        #expect(used.provider == .anthropicByok && used.model == "claude-haiku-5-5" && used.api().anthropicApiKey == "key")
        #expect(ProviderChoice.effective(saved) { $0 == .antigravity } == saved, "an installed provider is kept")
        #expect(ProviderChoice.effective(config()) { _ in false } == config(), "no key, no change")
        #expect(ProviderChoice.effective(config { $0.byok.anthropicApiKey = "  " }) { _ in false }.provider == .antigravity)
        let openAi = config {
            $0.provider = .openAiByok
            $0.model = "gpt"
            $0.byok.anthropicApiKey = "key"
        }
        #expect(ProviderChoice.effective(openAi) { _ in true }.provider == .anthropicByok, "OpenAI has no key")
    }

    @Test func aModelUsedBeforeIsKept() {
        let saved = config {
            $0.byok.anthropicApiKey = "key"
            $0.defaultModels[.anthropicByok] = ModelChoice(model: "claude-sonnet-5-6", effort: .high)
        }
        #expect(ProviderChoice.effective(saved) { _ in false }.model == "claude-sonnet-5-6")
    }

    @Test func saysWhatIsMissing() {
        #expect(ProviderChoice.problem(config()) { _ in true } == nil)
        #expect(ProviderChoice.problem(config()) { _ in false }?.contains("not installed") == true)
        #expect(ProviderChoice.problem(config { $0.provider = .geminiByok }) { _ in true }?.contains("no API key") == true)
    }

    @Test func theCommandLineWins() {
        let saved = config { $0.byok.anthropicApiKey = "key" }
        var options = RunOptions(goal: "x")
        #expect(ProviderChoice.forRun(saved, options) { _ in false }.provider == .anthropicByok)
        options.model = "claude-opus-5-6"
        options.effort = .high
        options.noCursor = true
        let used = ProviderChoice.forRun(saved, options) { _ in false }
        #expect(used.model == "claude-opus-5-6" && used.reasoningEffort == .high && !used.animateCursor)
        // A provider without a model does not get the saved provider's model.
        let codex = ProviderChoice.forRun(saved, RunOptions(goal: "x", provider: .codex)) { _ in false }
        #expect(codex.provider == .codex && codex.model == fallbackModels(.codex)[0].id)
        let same = ProviderChoice.forRun(saved, RunOptions(goal: "x", provider: .antigravity)) { _ in false }
        #expect(same.provider == .antigravity && same.model == saved.model)
    }
}

@Suite struct SettingsTests {
    @Test func savesOneChangeAndNotTheStandIn() throws {
        let dir = TempDir()
        let path = dir.file("config.json")
        var saved = AppConfig()
        saved.byok.anthropicApiKey = "key"
        try saved.save(to: path)
        let settings = Settings(path: path) { _ in false }
        #expect(settings.current.provider == .anthropicByok)

        // Another program, such as `eva set-api-key`, changed the file meanwhile.
        saved.byok.anthropicApiKey = "newer"
        try saved.save(to: path)
        try settings.change { $0.notchMode = .detailed }
        let file = AppConfig.load(from: path)
        #expect(file.notchMode == .detailed && file.provider == .antigravity && file.byok.anthropicApiKey == "newer")
        #expect(settings.current.notchMode == .detailed && settings.current.provider == .anthropicByok)
    }

    @Test func writesNothingUntilASettingChanges() {
        let dir = TempDir()
        let path = dir.file("config.json")
        _ = Settings(path: path) { _ in false }.current
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    @Test func neverReplacesAFileItCannotRead() throws {
        let dir = TempDir()
        let path = dir.file("config.json")
        try Data("{ broken".utf8).write(to: path)
        let settings = Settings(path: path) { _ in true }
        #expect(throws: EvaError.self) { try settings.change { $0.confirmDialogEnabled = false } }
        #expect(!settings.current.confirmDialogEnabled, "it still counts until Eva quits")
        #expect(try String(contentsOf: path, encoding: .utf8) == "{ broken")
    }
}
