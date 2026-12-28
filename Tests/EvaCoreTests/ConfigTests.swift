import Foundation
import Testing
@testable import EvaCore

@Suite struct ConfigTests {
    @Test func accountsKeepSeparateModelsAndApiSettings() throws {
        var c = AppConfig()
        c.provider = .codex
        c.model = "gpt-6-luna"
        try c.addAccount(.codex, name: "Work", model: "gpt-6-astra")
        #expect(throws: EvaError.self) { try c.addAccount(.codex, name: "work", model: "duplicate") }
        let id = c.accountId(.codex)
        c.selectAccount(.codex, id: nil, fallback: "unused")
        #expect(c.model == "gpt-6-luna")
        c.selectAccount(.codex, id: id, fallback: "unused")
        #expect(c.model == "gpt-6-astra")
        c.byok.openaiApiKey = "default-only"
        try c.addAccount(.openAiByok, name: "Gateway", model: "custom")
        let loaded = try roundTrip(c)
        #expect(loaded.api().openaiApiKey.isEmpty)
        #expect(loaded.accountId(.codex) == id)
        #expect(loaded == c)
    }

    @Test func defaultConfigUsesHeliumLowAndSafeHotkey() {
        var cfg = AppConfig()
        #expect(cfg.provider == .antigravity)
        #expect(cfg.model == "gemini-helium")
        #expect(cfg.reasoningEffort == .low)
        #expect(cfg.hotkeys.toggleNotch == "Alt+Shift+Space")
        #expect(cfg.hotkeys.evaLens == "Alt+Shift+L")
        #expect(cfg.voice.steerWordStride == 3)
        #expect(cfg.voice.contextualCorrection)
        #expect(!cfg.voice.speakerFilterEnabled)
        #expect(cfg.voice.feedbackMode == .silent)
        #expect(cfg.streamingExecution)
        #expect(!cfg.pointerIndependentMode)
        #expect(cfg.networkHealthMonitoring)
        #expect(cfg.notchMode == .compact)
        #expect(cfg.notchMode.toggled == .detailed)
        #expect(cfg.readinessTtlSecs == 120)
        cfg.model = "gemini-4-neon-high"
        cfg.normalizeModelVariant()
        #expect(cfg.model == "gemini-4-neon")
        #expect(cfg.reasoningEffort == .high)
    }

    @Test func notchAndTrayPreferencesAreIndependentAndSurviveAReload() throws {
        // Configs written before these settings existed must still load cleanly:
        // close_to_tray defaults to true so closing keeps the Dynamic Notch & tray alive,
        // while hide_notch and launch_at_startup default to false.
        var cfg = try reload(AppConfig(), without: "hide_notch", "close_to_tray", "launch_at_startup")
        #expect(!cfg.hideNotch)
        #expect(cfg.closeToTray)
        #expect(!cfg.launchAtStartup)
        #expect(cfg.voice.idleUnloadSecs == 300)

        cfg.hideNotch = true
        cfg.closeToTray = false
        cfg = try roundTrip(cfg)
        #expect(cfg.hideNotch)
        #expect(!cfg.closeToTray, "the two settings are independent")
    }

    @Test func speechModelFollowsTheConfiguredFile() {
        for model in SpeechModel.all {
            #expect(SpeechModel.fromPath(#"C:\gigaam\models\"# + model.fileName) == model)
        }
        #expect(SpeechModel.fromPath("nemotron-3.5-asr-streaming-0.6b-Q8_0.gguf") == .cohere2Nano)
    }

    @Test func providerRoundtrip() {
        for p in ProviderKind.all { #expect(ProviderKind.fromId(p.id) == p) }
    }

    @Test func privacyExcludedAppsBlockPasswordManagersAndSurviveOldConfigs() throws {
        let cfg = try reload(AppConfig(), without: "excluded_apps")
        #expect(cfg.isAppExcluded(processName: "1Password.exe", windowTitle: "Personal Vault"))
        #expect(cfg.isAppExcluded(processName: "Bitwarden.exe", windowTitle: ""))
        #expect(cfg.isAppExcluded(processName: "KeePassXC.exe", windowTitle: "Passwords.kdbx"))
        #expect(cfg.isAppExcluded(processName: "chrome.exe", windowTitle: "1Password — Unlock Vault"))
        #expect(!cfg.isAppExcluded(processName: "chrome.exe", windowTitle: "YouTube"))
        #expect(!cfg.isAppExcluded(processName: "CalculatorApp.exe", windowTitle: "Calculator"))
    }

    // MARK: File format and migrations

    /// Written by hand with only the required keys plus one unknown key.
    static let oldFile = """
        {
          "future_setting": {"a": [1, 2]},
          "default_models": {"open-code": ["OpenCode/GLM-5.3-flash-free", "high"], "open-ai-byok": ["gpt-x", "xhigh"]},
          "accounts": [{"id": "67e55044-10b1-426f-9247-bb680e5fe0c8", "name": "Work", "kind": "codex",
                        "selected": true, "model": "m", "effort": "medium"}],
          "provider": "antigravity", "model": "gemini-helium-medium", "reasoning_effort": "low",
          "max_steps": 24, "animate_cursor": false, "cursor_glide_ms": 90, "dom_event_steering": true,
          "dom_debounce_ms": 85, "human_override_enabled": false,
          "hotkeys": {"toggle_notch": "F1", "emergency_stop": "Escape"},
          "voice": {"enabled": true, "input_device": null, "transcribe_dll_path": "a", "stt_model_path": "b",
                    "vad_model_path": "c", "steer_word_stride": 3, "vad_silence_ms": 512, "n_threads": 4,
                    "use_vulkan": false},
          "byok": {}
        }
        """

    @Test func oldFilesLoadAndMigrate() throws {
        try withTempDir { dir in
            let path = dir.file("Eva-Computer/config.json")
            #expect(AppConfig.load(from: path) == AppConfig(), "a missing file gives the defaults")
            try path.deletingLastPathComponent().createDirectories()
            try path.writeText(Self.oldFile)
            let cfg = AppConfig.load(from: path)
            #expect(cfg.maxSteps == 0)
            #expect(cfg.voice.vadSilenceMs == 780)
            #expect(cfg.model == "gemini-helium")
            #expect(cfg.reasoningEffort == .medium)
            #expect(cfg.defaultModels[.openCode] == ModelChoice(model: "default", effort: .high))
            #expect(cfg.defaultModels[.openAiByok]?.effort == .xhigh)
            #expect(cfg.accountId(.codex)?.hyphenated == "67e55044-10b1-426f-9247-bb680e5fe0c8")
            #expect(cfg.hotkeys.toggleNotch == "F1" && cfg.hotkeys.evaLens == "Alt+Shift+L")
            #expect(!cfg.animateCursor && cfg.cursorGlideMs == 90 && cfg.closeToTray)

            try cfg.save(to: path)
            #expect(AppConfig.load(from: path) == cfg)
            try path.writeText("{ broken")
            #expect(AppConfig.load(from: path) == AppConfig())
        }
    }

    @Test func savedFilesUseSerdeNames() throws {
        var cfg = AppConfig()
        cfg.provider = .openCode
        cfg.saveModel()
        try cfg.addAccount(.openAiByok, name: "Gateway", model: "custom")
        let json = try JSONValue(encoding: cfg)
        #expect(json["provider"] == "open-ai-byok")
        #expect(json["default_models"] == ["open-code": ["gemini-helium", "low"]])
        #expect(json["voice"]?["input_device"] == .null)
        #expect(json["voice"]?["speaker_threshold"]?.jsonString == "0.72")
        let id = try #require(json["accounts"]?[0]?["id"]?.stringValue)
        #expect(id == id.lowercased())
        #expect(json.objectValue?.count == 30)
        #expect(json["voice"]?.objectValue?.count == 15)
    }

    @Test func switchingProvidersReplacesForeignModels() {
        var cfg = AppConfig()
        for (provider, model, expected) in [
            (ProviderKind.antigravity, "gpt-6.3-astra", "gemini-helium"),
            (.codex, "gemini-helium", "gpt-6.3-astra"),
            (.claude, "", "claude-sonnet-5-6"),
            (.codex, "custom-high", "custom-high"),
        ] {
            cfg.provider = provider
            cfg.model = model
            cfg.normalizeModelVariant()
            #expect(cfg.model == expected)
        }
    }
}
