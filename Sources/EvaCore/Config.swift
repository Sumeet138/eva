import Foundation

/// The raw value is the JSON form. Use `id` for command lines, folders and lookups: the two differ for
/// OpenCode (`open-code` / `opencode`) and OpenAI (`open-ai-byok` / `openai-byok`).
public enum ProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case antigravity
    case codex
    case claude
    case cursor
    case openCode = "open-code"
    case grok
    case kiro
    case pi
    case openAiByok = "open-ai-byok"
    case anthropicByok = "anthropic-byok"
    case geminiByok = "gemini-byok"

    public static let all: [ProviderKind] = allCases
    public static let allByos: [ProviderKind] = all.filter { !$0.isByok }

    public var id: String {
        switch self {
        case .openCode: "opencode"
        case .openAiByok: "openai-byok"
        default: rawValue
        }
    }

    public var displayName: String {
        switch self {
        case .antigravity: "Antigravity (Gemini)"
        case .codex: "ChatGPT / Codex"
        case .claude: "Claude Code"
        case .cursor: "Cursor"
        case .openCode: "OpenCode"
        case .grok: "Grok"
        case .kiro: "Kiro"
        case .pi: "Pi"
        case .openAiByok: "OpenAI (BYOK)"
        case .anthropicByok: "Anthropic (BYOK)"
        case .geminiByok: "Gemini (BYOK)"
        }
    }

    public var shortName: String {
        switch self {
        case .antigravity: "Antigravity"
        case .codex: "Codex"
        case .claude: "Claude"
        case .cursor: "Cursor"
        case .openCode: "OpenCode"
        case .grok: "Grok"
        case .kiro: "Kiro"
        case .pi: "Pi"
        case .openAiByok: "OpenAI"
        case .anthropicByok: "Anthropic"
        case .geminiByok: "Gemini"
        }
    }

    public static func fromId(_ s: String) -> ProviderKind? {
        switch s.trimmed().asciiLowercased() {
        case "antigravity", "agy": .antigravity
        case "codex": .codex
        case "claude": .claude
        case "cursor": .cursor
        case "opencode": .openCode
        case "grok": .grok
        case "kiro": .kiro
        case "pi": .pi
        case "openai", "openai-byok": .openAiByok
        case "anthropic", "anthropic-byok": .anthropicByok
        case "gemini", "gemini-byok": .geminiByok
        default: nil
        }
    }

    public var isByok: Bool { self == .openAiByok || self == .anthropicByok || self == .geminiByok }
}

public enum ReasoningEffort: String, Codable, CaseIterable, Sendable {
    case low, medium, high, xhigh

    /// `as_str`
    public var asStr: String { rawValue }

    public var label: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "XHigh"
        }
    }

    public static func fromStrLoose(_ s: String) -> ReasoningEffort? {
        switch s.trimmed().asciiLowercased() {
        case "low", "minimal": .low
        case "medium", "med": .medium
        case "high": .high
        case "xhigh", "max", "extra": .xhigh
        default: nil
        }
    }
}

public struct HotkeyConfig: Codable, Equatable, Sendable {
    /// Non-conflicting with Handy's Alt+Space and Ctrl+Shift+Space.
    public var toggleNotch = "Alt+Shift+Space"
    /// Emergency stop key (always Escape during active execution).
    public var emergencyStop = "Escape"
    /// Hold-to-select Eva Lens visual selection hotkey.
    public var evaLens = "Alt+Shift+L"

    public init() {}

    enum CodingKeys: String, CodingKey {
        case toggleNotch = "toggle_notch"
        case emergencyStop = "emergency_stop"
        case evaLens = "eva_lens"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        toggleNotch = try c.decode(String.self, forKey: .toggleNotch)
        emergencyStop = try c.decode(String.self, forKey: .emergencyStop)
        evaLens = try c.decode(.evaLens, default: "Alt+Shift+L")
    }
}

public enum VoiceFeedbackMode: String, Codable, CaseIterable, Sendable {
    case silent, brief, conversational
}

public enum NotchMode: String, Codable, CaseIterable, Sendable {
    /// Sleek single-row monotone Dynamic Island pill with expandable/hideable output drawer.
    case compact
    /// Full original multi-row notch showing live speech, plan, tools, and reply.
    case detailed

    public var label: String { self == .compact ? "Compact" : "Detailed" }
    public var toggled: NotchMode { self == .compact ? .detailed : .compact }
}

public struct VoiceConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// Auto-start always-on mic on app launch (pressing Alt+Shift+Space always toggles always-on mic ON/OFF).
    public var alwaysListening: Bool
    /// Preferred microphone device name (`nil` = system default input device).
    public var inputDevice: String?
    public var transcribeDllPath: String
    public var sttModelPath: String
    public var vadModelPath: String
    /// Number of new words before firing an incremental mid-flight steer.
    public var steerWordStride: Int
    public var vadSilenceMs: UInt64
    public var nThreads: Int32
    public var useVulkan: Bool
    /// Context-aware phonetic normalization for app names & visible controls (never rewrites quoted/dictated text).
    public var contextualCorrection: Bool
    /// Opt-in on-device speaker filtering (off by default; Stop always bypasses speaker checks).
    public var speakerFilterEnabled: Bool
    /// Cosine similarity threshold for enrolled speaker verification (0.50..0.95).
    public var speakerThreshold: Float
    /// Optional spoken feedback mode.
    public var feedbackMode: VoiceFeedbackMode
    /// Unload the local STT model from RAM after this many idle seconds (0 = never unload).
    public var idleUnloadSecs: UInt64

    public init() {
        let pack = (Paths.localDataRoot() ?? URL(filePath: "")).appending(path: "Eva-Computer/voice-0.6")
        enabled = true
        alwaysListening = false
        inputDevice = nil
        transcribeDllPath = pack.file(Paths.transcribeLib).path
        sttModelPath = findMoonshineMedium() ?? pack.file(SpeechModel.moonshine.fileName).path
        vadModelPath = pack.file("silero_vad.onnx").path
        steerWordStride = 3
        vadSilenceMs = 780
        nThreads = 4
        useVulkan = false
        contextualCorrection = true
        speakerFilterEnabled = false
        speakerThreshold = 0.72
        feedbackMode = .silent
        idleUnloadSecs = 300
    }

    enum CodingKeys: String, CodingKey {
        case enabled
        case alwaysListening = "always_listening"
        case inputDevice = "input_device"
        case transcribeDllPath = "transcribe_dll_path"
        case sttModelPath = "stt_model_path"
        case vadModelPath = "vad_model_path"
        case steerWordStride = "steer_word_stride"
        case vadSilenceMs = "vad_silence_ms"
        case nThreads = "n_threads"
        case useVulkan = "use_vulkan"
        case contextualCorrection = "contextual_correction"
        case speakerFilterEnabled = "speaker_filter_enabled"
        case speakerThreshold = "speaker_threshold"
        case feedbackMode = "feedback_mode"
        case idleUnloadSecs = "idle_unload_secs"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        alwaysListening = try c.decode(.alwaysListening, default: false)
        inputDevice = try c.decodeIfPresent(String.self, forKey: .inputDevice)
        transcribeDllPath = try c.decode(String.self, forKey: .transcribeDllPath)
        sttModelPath = try c.decode(String.self, forKey: .sttModelPath)
        vadModelPath = try c.decode(String.self, forKey: .vadModelPath)
        steerWordStride = try c.decodeCount(.steerWordStride)
        vadSilenceMs = try c.decode(UInt64.self, forKey: .vadSilenceMs)
        nThreads = try c.decode(Int32.self, forKey: .nThreads)
        useVulkan = try c.decode(Bool.self, forKey: .useVulkan)
        contextualCorrection = try c.decode(.contextualCorrection, default: true)
        speakerFilterEnabled = try c.decode(.speakerFilterEnabled, default: false)
        speakerThreshold = try c.decode(.speakerThreshold, default: 0.72)
        feedbackMode = try c.decode(.feedbackMode, default: .silent)
        idleUnloadSecs = try c.decode(.idleUnloadSecs, default: 300)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(alwaysListening, forKey: .alwaysListening)
        // Written as null when unset.
        try c.encode(inputDevice, forKey: .inputDevice)
        try c.encode(transcribeDllPath, forKey: .transcribeDllPath)
        try c.encode(sttModelPath, forKey: .sttModelPath)
        try c.encode(vadModelPath, forKey: .vadModelPath)
        try c.encode(steerWordStride, forKey: .steerWordStride)
        try c.encode(vadSilenceMs, forKey: .vadSilenceMs)
        try c.encode(nThreads, forKey: .nThreads)
        try c.encode(useVulkan, forKey: .useVulkan)
        try c.encode(contextualCorrection, forKey: .contextualCorrection)
        try c.encode(speakerFilterEnabled, forKey: .speakerFilterEnabled)
        try c.encode(speakerThreshold, forKey: .speakerThreshold)
        try c.encode(feedbackMode, forKey: .feedbackMode)
        try c.encode(idleUnloadSecs, forKey: .idleUnloadSecs)
    }
}

/// Speech models offered in Settings. The configured `sttModelPath` decides which one is active.
public enum SpeechModel: CaseIterable, Sendable {
    case cohere2Nano, moonshine, gigaAm

    public static let all: [SpeechModel] = allCases

    public static func fromPath(_ path: String) -> SpeechModel {
        let name = (path.unicodeScalars.split(omittingEmptySubsequences: false) { $0 == "\\" || $0 == "/" }.last
            .map { String($0) } ?? path).asciiLowercased()
        if name.containsText("cohere") { return .cohere2Nano }
        if name.containsText("gigaam") { return .gigaAm }
        if name.containsText("moonshine") { return .moonshine }
        return .cohere2Nano
    }

    public var label: String {
        switch self {
        case .cohere2Nano: "Cohere Transcribe 2 Nano"
        case .moonshine: "Moonshine Medium"
        case .gigaAm: "GigaAM v4"
        }
    }

    public var languages: String {
        switch self {
        case .cohere2Nano: "Cohere 2 (14 lang)"
        case .moonshine: "Moonshine (EN)"
        case .gigaAm: "GigaAM (RU+EN)"
        }
    }

    public var quantLabel: String { self == .cohere2Nano ? "Q4_K_M" : "Q8_0" }

    public var fileName: String {
        switch self {
        case .cohere2Nano: "cohere-transcribe-2.0-nano-Q4_K_M.gguf"
        case .moonshine: "moonshine-streaming-medium-Q8_0.gguf"
        case .gigaAm: "gigaam-v4-e2e-rnnt-Q8_0.gguf"
        }
    }

    public func installedPath() -> String? {
        switch self {
        case .cohere2Nano: findCohere2Nano()
        case .moonshine: findMoonshineMedium()
        case .gigaAm: findLocalModel(["models/\(fileName)", "voice-0.6/\(fileName)"])
        }
    }
}

private func findLocalModel(_ candidates: [String]) -> String? {
    guard let base = Paths.localDataRoot()?.appending(path: "Eva-Computer") else { return nil }
    return candidates.lazy.map(base.file).first(where: \.isFile)?.path
}

private func findHuggingFaceModel(repo: String, file: String) -> String? {
    Paths.homeDir()?.appending(path: ".cache/huggingface/hub/\(repo)/snapshots").entries()?
        .lazy.map { $0.file(file) }.first(where: \.isFile)?.path
}

public func findCohere2Nano() -> String? {
    findLocalModel([
        "models/cohere-transcribe-2.0-nano-Q4_K_M.gguf",
        "voice-0.6/cohere-transcribe-2.0-nano-Q4_K_M.gguf",
        "models/cohere-transcribe-2.0-nano-Q8_0.gguf",
        "voice-0.6/cohere-transcribe-2.0-nano-Q8_0.gguf",
    ])
}

public func findMoonshineMedium() -> String? {
    findLocalModel([
        "models/moonshine-streaming-medium-Q8_0.gguf",
        "voice-0.6/moonshine-streaming-medium-Q8_0.gguf",
        "models/moonshine-streaming-medium-F16.gguf",
    ]) ?? findHuggingFaceModel(
        repo: "models--handy-computer--moonshine-streaming-medium-gguf",
        file: "moonshine-streaming-medium-Q8_0.gguf"
    )
}

public func moonshineMediumInstalled() -> Bool { findMoonshineMedium() != nil }

private func findHandyQ8Nemotron() -> String? {
    findHuggingFaceModel(
        repo: "models--handy-computer--nemotron-3.5-asr-streaming-0.6b-gguf",
        file: "nemotron-3.5-asr-streaming-0.6b-Q8_0.gguf"
    )
}

public struct ByokConfig: Codable, Equatable, Sendable {
    public var openaiApiKey = ""
    public var openaiBaseUrl = ""
    public var anthropicApiKey = ""
    public var anthropicBaseUrl = ""
    public var geminiApiKey = ""
    public var geminiBaseUrl = ""

    public init() {}

    enum CodingKeys: String, CodingKey {
        case openaiApiKey = "openai_api_key"
        case openaiBaseUrl = "openai_base_url"
        case anthropicApiKey = "anthropic_api_key"
        case anthropicBaseUrl = "anthropic_base_url"
        case geminiApiKey = "gemini_api_key"
        case geminiBaseUrl = "gemini_base_url"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        openaiApiKey = try c.decode(.openaiApiKey, default: "")
        openaiBaseUrl = try c.decode(.openaiBaseUrl, default: "")
        anthropicApiKey = try c.decode(.anthropicApiKey, default: "")
        anthropicBaseUrl = try c.decode(.anthropicBaseUrl, default: "")
        geminiApiKey = try c.decode(.geminiApiKey, default: "")
        geminiBaseUrl = try c.decode(.geminiBaseUrl, default: "")
    }
}

public struct ProviderAccount: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: ProviderKind
    public var selected: Bool
    public var model: String
    public var effort: ReasoningEffort
    public var api: ByokConfig

    public init(
        id: UUID = UUID(), name: String, kind: ProviderKind, selected: Bool = false, model: String,
        effort: ReasoningEffort, api: ByokConfig = ByokConfig()
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.selected = selected
        self.model = model
        self.effort = effort
        self.api = api
    }

    enum CodingKeys: String, CodingKey { case id, name, kind, selected, model, effort, api }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(ProviderKind.self, forKey: .kind)
        selected = try c.decode(Bool.self, forKey: .selected)
        model = try c.decode(String.self, forKey: .model)
        effort = try c.decode(ReasoningEffort.self, forKey: .effort)
        api = try c.decode(.api, default: ByokConfig())
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id.hyphenated, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(kind, forKey: .kind)
        try c.encode(selected, forKey: .selected)
        try c.encode(model, forKey: .model)
        try c.encode(effort, forKey: .effort)
        try c.encode(api, forKey: .api)
    }
}

/// The model and effort remembered for a provider's default account. JSON form: `["model", "low"]`.
public struct ModelChoice: Codable, Equatable, Sendable {
    public var model: String
    public var effort: ReasoningEffort

    public init(model: String, effort: ReasoningEffort) {
        self.model = model
        self.effort = effort
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        model = try c.decode(String.self)
        effort = try c.decode(ReasoningEffort.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(model)
        try c.encode(effort)
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public var accounts: [ProviderAccount] = []
    public var defaultModels: [ProviderKind: ModelChoice] = [:]
    public var provider: ProviderKind = .antigravity
    public var model = "gemini-helium"
    public var reasoningEffort: ReasoningEffort = .low
    /// Zero uses the no-progress guard. Positive custom values remain hard turn limits.
    public var maxSteps = 0
    public var animateCursor = true
    public var cursorGlideMs: UInt64 = 180
    public var domEventSteering = true
    public var domDebounceMs: UInt64 = 85
    public var humanOverrideEnabled = false
    /// Execute validated streamed actions incrementally as tokens arrive.
    public var streamingExecution = true
    /// Never move the physical OS cursor; explain when a foreground pointer is required.
    public var pointerIndependentMode = false
    /// Log local decision controller choices alongside the planner without double-dispatching.
    public var controllerObservationMode = false
    /// Short TTL for the scoped provider readiness cache (seconds).
    public var readinessTtlSecs: UInt64 = 120
    /// Monitor network reachability & latency to distinguish weak internet from slow providers.
    public var networkHealthMonitoring = true
    /// Dynamic Notch presentation style (`compact` animated pill or `detailed` 4-row HUD).
    public var notchMode: NotchMode = .compact
    /// "Open WhatsApp" opens the installed app when there is one. Off: the website, as before.
    public var preferDesktopApps = false
    /// The user's mouse and keyboard pause Eva, and Esc stops it on the second press within a second.
    /// Off: one Esc stops Eva and the user's input is not watched, as before.
    public var takeoverEnabled = false
    /// Per name, "app" or "web". It overrides `preferDesktopApps` for that name.
    public var launchPreferences: [String: String] = [:]
    /// Keep the notch off screen. Shortcuts, the menu bar icon and Esc keep working.
    public var hideNotch = false
    /// Closing the companion window keeps the Dynamic Notch & hotkeys active.
    public var closeToTray = true
    /// Launch Eva quietly in the background at login.
    public var launchAtStartup = false
    /// Apps excluded from accessibility reads and screenshots for privacy (password managers, etc.).
    public var excludedApps: [String] = defaultExcludedApps()
    /// Stamp `#1..#48` Set-of-Mark badges onto model-bound screenshots for accurate picking.
    public var setOfMarkEnabled = true
    /// Optional deep-model ID to escalate to for ONE recovery turn after repeated stuck/stale errors.
    public var stuckEscalationModel = ""
    /// Show a native confirm dialog before consequential actions.
    public var confirmDialogEnabled = true
    public var hotkeys = HotkeyConfig()
    public var voice: VoiceConfig
    public var byok = ByokConfig()

    public init() { voice = VoiceConfig() }

    enum CodingKeys: String, CodingKey {
        case accounts
        case defaultModels = "default_models"
        case provider
        case model
        case reasoningEffort = "reasoning_effort"
        case maxSteps = "max_steps"
        case animateCursor = "animate_cursor"
        case cursorGlideMs = "cursor_glide_ms"
        case domEventSteering = "dom_event_steering"
        case domDebounceMs = "dom_debounce_ms"
        case humanOverrideEnabled = "human_override_enabled"
        case streamingExecution = "streaming_execution"
        case pointerIndependentMode = "pointer_independent_mode"
        case controllerObservationMode = "controller_observation_mode"
        case readinessTtlSecs = "readiness_ttl_secs"
        case networkHealthMonitoring = "network_health_monitoring"
        case notchMode = "notch_mode"
        case preferDesktopApps = "prefer_desktop_apps"
        case launchPreferences = "launch_preferences"
        case takeoverEnabled = "takeover_enabled"
        case hideNotch = "hide_notch"
        case closeToTray = "close_to_tray"
        case launchAtStartup = "launch_at_startup"
        case excludedApps = "excluded_apps"
        case setOfMarkEnabled = "set_of_mark_enabled"
        case stuckEscalationModel = "stuck_escalation_model"
        case confirmDialogEnabled = "confirm_dialog_enabled"
        case hotkeys, voice, byok
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try c.decode(.accounts, default: [])
        // A dictionary keyed by a string enum would otherwise be coded as an array.
        for (key, choice) in try c.decode(.defaultModels, default: [String: ModelChoice]()) {
            guard let kind = ProviderKind(rawValue: key) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .defaultModels, in: c, debugDescription: "unknown provider \(key)")
            }
            defaultModels[kind] = choice
        }
        provider = try c.decode(ProviderKind.self, forKey: .provider)
        model = try c.decode(String.self, forKey: .model)
        reasoningEffort = try c.decode(ReasoningEffort.self, forKey: .reasoningEffort)
        maxSteps = try c.decodeCount(.maxSteps)
        animateCursor = try c.decode(Bool.self, forKey: .animateCursor)
        cursorGlideMs = try c.decode(UInt64.self, forKey: .cursorGlideMs)
        domEventSteering = try c.decode(Bool.self, forKey: .domEventSteering)
        domDebounceMs = try c.decode(UInt64.self, forKey: .domDebounceMs)
        humanOverrideEnabled = try c.decode(Bool.self, forKey: .humanOverrideEnabled)
        streamingExecution = try c.decode(.streamingExecution, default: true)
        pointerIndependentMode = try c.decode(.pointerIndependentMode, default: false)
        controllerObservationMode = try c.decode(.controllerObservationMode, default: false)
        readinessTtlSecs = try c.decode(.readinessTtlSecs, default: 120)
        networkHealthMonitoring = try c.decode(.networkHealthMonitoring, default: true)
        notchMode = try c.decode(.notchMode, default: .compact)
        preferDesktopApps = try c.decode(.preferDesktopApps, default: false)
        launchPreferences = try c.decode(.launchPreferences, default: [:])
        takeoverEnabled = try c.decode(.takeoverEnabled, default: false)
        hideNotch = try c.decode(.hideNotch, default: false)
        closeToTray = try c.decode(.closeToTray, default: true)
        launchAtStartup = try c.decode(.launchAtStartup, default: false)
        excludedApps = try c.decode(.excludedApps, default: defaultExcludedApps())
        setOfMarkEnabled = try c.decode(.setOfMarkEnabled, default: true)
        stuckEscalationModel = try c.decode(.stuckEscalationModel, default: "")
        confirmDialogEnabled = try c.decode(.confirmDialogEnabled, default: true)
        hotkeys = try c.decode(HotkeyConfig.self, forKey: .hotkeys)
        voice = try c.decode(VoiceConfig.self, forKey: .voice)
        byok = try c.decode(ByokConfig.self, forKey: .byok)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(accounts, forKey: .accounts)
        try c.encode(
            Dictionary(uniqueKeysWithValues: defaultModels.map { ($0.key.rawValue, $0.value) }), forKey: .defaultModels)
        try c.encode(provider, forKey: .provider)
        try c.encode(model, forKey: .model)
        try c.encode(reasoningEffort, forKey: .reasoningEffort)
        try c.encode(maxSteps, forKey: .maxSteps)
        try c.encode(animateCursor, forKey: .animateCursor)
        try c.encode(cursorGlideMs, forKey: .cursorGlideMs)
        try c.encode(domEventSteering, forKey: .domEventSteering)
        try c.encode(domDebounceMs, forKey: .domDebounceMs)
        try c.encode(humanOverrideEnabled, forKey: .humanOverrideEnabled)
        try c.encode(streamingExecution, forKey: .streamingExecution)
        try c.encode(pointerIndependentMode, forKey: .pointerIndependentMode)
        try c.encode(controllerObservationMode, forKey: .controllerObservationMode)
        try c.encode(readinessTtlSecs, forKey: .readinessTtlSecs)
        try c.encode(networkHealthMonitoring, forKey: .networkHealthMonitoring)
        try c.encode(notchMode, forKey: .notchMode)
        try c.encode(preferDesktopApps, forKey: .preferDesktopApps)
        try c.encode(launchPreferences, forKey: .launchPreferences)
        try c.encode(takeoverEnabled, forKey: .takeoverEnabled)
        try c.encode(hideNotch, forKey: .hideNotch)
        try c.encode(closeToTray, forKey: .closeToTray)
        try c.encode(launchAtStartup, forKey: .launchAtStartup)
        try c.encode(excludedApps, forKey: .excludedApps)
        try c.encode(setOfMarkEnabled, forKey: .setOfMarkEnabled)
        try c.encode(stuckEscalationModel, forKey: .stuckEscalationModel)
        try c.encode(confirmDialogEnabled, forKey: .confirmDialogEnabled)
        try c.encode(hotkeys, forKey: .hotkeys)
        try c.encode(voice, forKey: .voice)
        try c.encode(byok, forKey: .byok)
    }
}

extension AppConfig {
    public func isAppExcluded(processName: String, windowTitle: String) -> Bool {
        isExcludedApp(excludedApps, processName: processName, windowTitle: windowTitle)
    }

    /// The selected named account, or `nil` when the provider's default account is in use.
    public func account(_ kind: ProviderKind) -> ProviderAccount? {
        accounts.first { $0.kind == kind && $0.selected }
    }

    public func accountId(_ kind: ProviderKind) -> UUID? { account(kind)?.id }

    /// API keys and base URLs for the active provider and account.
    public func api() -> ByokConfig {
        if let a = account(provider), a.kind.isByok { return a.api }
        return byok
    }

    public mutating func saveModel() {
        if let i = accounts.firstIndex(where: { $0.kind == provider && $0.selected }) {
            accounts[i].model = model
            accounts[i].effort = reasoningEffort
        } else {
            defaultModels[provider] = ModelChoice(model: model, effort: reasoningEffort)
        }
    }

    /// `id` is `nil` for the provider's default account.
    public mutating func selectAccount(_ kind: ProviderKind, id: UUID?, fallback: String) {
        saveModel()
        for i in accounts.indices where accounts[i].kind == kind {
            accounts[i].selected = accounts[i].id == id
        }
        let choice = account(kind).map { ModelChoice(model: $0.model, effort: $0.effort) }
            ?? defaultModels[kind]
            ?? ModelChoice(model: fallback, effort: reasoningEffort)
        provider = kind
        model = choice.model
        reasoningEffort = choice.effort
    }

    /// Adds a named account and selects it.
    public mutating func addAccount(_ kind: ProviderKind, name: String, model: String) throws {
        let name = name.trimmed()
        guard !name.isEmpty, name.scalarCount <= 40 else {
            throw EvaError("Enter a name of up to 40 characters.")
        }
        guard !name.equalsIgnoringASCIICase("Default"),
              !accounts.contains(where: { $0.kind == kind && $0.name.equalsIgnoringASCIICase(name) }) else {
            throw EvaError("Choose another account name.")
        }
        let account = ProviderAccount(name: name, kind: kind, model: model, effort: reasoningEffort)
        accounts.append(account)
        selectAccount(kind, id: account.id, fallback: model)
    }

    // MARK: Loading and saving

    public static func configPath() -> URL {
        Paths.configRoot().file("Eva-Computer/config.json")
    }

    public static func load() -> AppConfig { load(from: configPath()) }

    /// Reads and migrates a config file. A missing or invalid file gives the defaults.
    public static func load(from path: URL) -> AppConfig {
        guard let data = try? Data(contentsOf: path),
              var cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else { return AppConfig() }
        cfg.migrate()
        return cfg
    }

    private mutating func migrate() {
        normalizeModelVariant()
        // Retire the original 24-round default for existing installations.
        if maxSteps == 24 { maxSteps = 0 }
        // Upgrade legacy 512ms VAD silence (which chopped natural sentences mid-clause)
        if voice.vadSilenceMs <= 512 { voice.vadSilenceMs = 780 }
        // Auto-upgrade legacy Nemotron GGUF paths to Cohere 2 Nano (or Moonshine)
        let modelLower = voice.sttModelPath.asciiLowercased()
        if modelLower.containsText("nemotron-3.5-asr-streaming") {
            if let better = findCohere2Nano() ?? findMoonshineMedium() {
                voice.sttModelPath = better
            } else if modelLower.endsWith("q5_k_m.gguf"), let q8 = findHandyQ8Nemotron() {
                voice.sttModelPath = q8
            }
        }
        // Retire deleted OpenCode free model from saved Eva 2 configs so upgrading users
        // don't immediately hit "model not found" or free-tier limits.
        let retired = "opencode/glm-5.3-flash-free"
        if defaultModels[.openCode]?.model.equalsIgnoringASCIICase(retired) == true {
            defaultModels[.openCode]?.model = "default"
        }
        if provider == .openCode, model.equalsIgnoringASCIICase(retired) { model = "default" }
    }

    /// Migrates legacy combined Antigravity IDs like `"gemini-helium-low"` into clean base model
    /// `"gemini-helium"` + `reasoningEffort = .low` so effort is never duplicated in the UI.
    public mutating func normalizeModelVariant() {
        // Guard against cross-provider model mismatches (e.g. Antigravity + gpt-6.3-astra)
        let low = model.asciiLowercased()
        func foreign(_ prefixes: String...) -> Bool { low.isEmpty || prefixes.contains { low.startsWith($0) } }
        switch provider {
        case .antigravity where foreign("gpt-"): model = "gemini-helium"
        case .codex where foreign("gemini-", "claude-"): model = "gpt-6.3-astra"
        case .claude where foreign("gemini-", "gpt-"): model = "claude-sonnet-5-6"
        default: break
        }
        guard provider == .antigravity else { return }
        for effort in [ReasoningEffort.xhigh, .high, .medium, .low] {
            if let base = model.strippingSuffix("-" + effort.rawValue) {
                model = String(base)
                reasoningEffort = effort
                break
            }
        }
    }

    public func save() throws { try save(to: Self.configPath()) }

    public func save(to path: URL) throws {
        let parent = path.deletingLastPathComponent()
        do {
            try parent.createDirectories()
        } catch {
            throw EvaError("failed to create config dir \(parent.path): \(error.localizedDescription)")
        }
        let body = try prettyJSON()
        do {
            try path.writeText(body)
        } catch {
            throw EvaError("failed to write config \(path.path): \(error.localizedDescription)")
        }
    }

    // MARK: Labels

    public func modelDisplayName() -> String {
        switch model {
        case "gemini-helium": "Gemini Helium"
        case "gemini-4-neon": "Gemini Neon"
        case "gemini-4-carbon": "Gemini Carbon"
        case "gemini-4-hydrogen": "Gemini Hydrogen"
        case "gemini-pro-orchestrator-neon": "Orchestrator (Neon)"
        case "gemini-pro-orchestrator": "Orchestrator (Carbon)"
        case "claude-opus-5-6": "Claude Opus 5.6"
        case "claude-sonnet-5-6": "Claude Sonnet 5.6"
        case "claude-fable-5-2": "Claude Fable 5.2"
        case "claude-haiku-5-5": "Claude Haiku 5.5"
        case "claude-opus-5-5": "Claude Opus 5.5"
        case "claude-sonnet-5-5": "Claude Sonnet 5.5"
        case "claude-fable-5-1": "Claude Fable 5.1"
        case "claude-sonnet-4-6": "Claude Sonnet 4.6"
        default:
            model.replacingText("gemini-4-", with: "")
                .replacingText("gemini-", with: "")
                .replacingText("-", with: " ")
        }
    }

    /// Row 1 under Eva in the sidebar: model name + reasoning effort (e.g. "Gemini Helium · Low").
    public func modelEffortLabel() -> String {
        let name = modelDisplayName()
        return model.containsText("orchestrator") || provider.isByok ? name : "\(name) · \(reasoningEffort.label)"
    }

    public func modelPillLabel() -> String {
        "\(account(provider)?.name ?? provider.shortName) · \(modelEffortLabel())"
    }
}

public func defaultExcludedApps() -> [String] {
    ["1password", "bitwarden", "keepass", "keepassxc", "lastpass", "dashlane", "protonpass"]
}

/// Lowercase app name without a Windows `.exe` ending, for matching settings shared between platforms.
func normalizeAppKey(_ name: String) -> String {
    let name = name.trimmed()
    return (name.strippingSuffix(".exe") ?? name.strippingSuffix(".EXE") ?? name[...]).asciiLowercased()
}

/// Checks whether a window's process name or title matches any configured privacy exclusion entry.
public func isExcludedApp(_ excluded: [String], processName: String, windowTitle: String) -> Bool {
    let process = normalizeAppKey(processName)
    let title = windowTitle.trimmed().asciiLowercased()
    return excluded.contains { raw in
        let entry = normalizeAppKey(raw)
        return !entry.isEmpty && (process.containsText(entry) || title.containsText(entry))
    }
}
