import EvaCore

public struct ModelInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var description: String
    /// Reasoning effort levels supported by this specific model (e.g. ["low","medium","high","xhigh"]).
    /// Empty means the model does not expose a separate reasoning effort selector.
    public var supportedEfforts: [String]

    public init(id: String, name: String, description: String = "", supportedEfforts: [String] = []) {
        self.id = id
        self.name = name
        self.description = description
        self.supportedEfforts = supportedEfforts
    }

    enum CodingKeys: String, CodingKey {
        case id, name, description
        case supportedEfforts = "supported_efforts"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        description = c.contains(.description) ? try c.decode(String.self, forKey: .description) : ""
        supportedEfforts = c.contains(.supportedEfforts) ? try c.decode([String].self, forKey: .supportedEfforts) : []
    }
}

public struct ProviderStatus: Codable, Equatable, Identifiable, Sendable {
    public var kind: ProviderKind
    public var id: String
    public var label: String
    public var shortLabel: String
    public var command: String
    public var executablePath: String?
    public var installed: Bool
    /// `nil` for unsupported probes, timeouts and unrecognized CLI errors.
    public var signedIn: Bool?
    /// Never written to JSON.
    public var accountEmail: String?
    public var loginCommand: String
    /// `acp`, `codex app-server`, `claude stream-json`, `byok-http-sse` and so on.
    public var transport: String
    public var supportsEffort: Bool
    public var effortLevels: [String]
    public var supportsVision: Bool
    public var models: [ModelInfo]
    public var source: String

    public init(
        kind: ProviderKind, id: String, label: String, shortLabel: String, command: String, executablePath: String?,
        installed: Bool, signedIn: Bool?, accountEmail: String?, loginCommand: String, transport: String,
        supportsEffort: Bool, effortLevels: [String], supportsVision: Bool, models: [ModelInfo], source: String
    ) {
        self.kind = kind
        self.id = id
        self.label = label
        self.shortLabel = shortLabel
        self.command = command
        self.executablePath = executablePath
        self.installed = installed
        self.signedIn = signedIn
        self.accountEmail = accountEmail
        self.loginCommand = loginCommand
        self.transport = transport
        self.supportsEffort = supportsEffort
        self.effortLevels = effortLevels
        self.supportsVision = supportsVision
        self.models = models
        self.source = source
    }

    enum CodingKeys: String, CodingKey {
        case kind, id, label, command, installed, models, source
        case shortLabel = "short_label"
        case executablePath = "executable_path"
        case signedIn = "signed_in"
        case loginCommand = "login_command"
        case transport = "protocol"
        case supportsEffort = "supports_effort"
        case effortLevels = "effort_levels"
        case supportsVision = "supports_vision"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(shortLabel, forKey: .shortLabel)
        try c.encode(command, forKey: .command)
        // Both are written as null when unknown.
        try c.encode(executablePath, forKey: .executablePath)
        try c.encode(installed, forKey: .installed)
        try c.encode(signedIn, forKey: .signedIn)
        try c.encode(loginCommand, forKey: .loginCommand)
        try c.encode(transport, forKey: .transport)
        try c.encode(supportsEffort, forKey: .supportsEffort)
        try c.encode(effortLevels, forKey: .effortLevels)
        try c.encode(supportsVision, forKey: .supportsVision)
        try c.encode(models, forKey: .models)
        try c.encode(source, forKey: .source)
    }
}

public struct ChatImage: Equatable, Sendable {
    public var mimeType: String
    public var base64Data: String

    public init(mimeType: String, base64Data: String) {
        self.mimeType = mimeType
        self.base64Data = base64Data
    }
}

public struct TurnRequest: Equatable, Sendable {
    public var systemPrompt: String
    public var prompt: String
    public var images: [ChatImage]
    public var model: String
    public var effort: ReasoningEffort
    /// True on step 1 of a task (starts a fresh session on warm ACP); false reuses the warm task session.
    public var newSession: Bool

    public init(
        systemPrompt: String, prompt: String, images: [ChatImage] = [], model: String, effort: ReasoningEffort,
        newSession: Bool
    ) {
        self.systemPrompt = systemPrompt
        self.prompt = prompt
        self.images = images
        self.model = model
        self.effort = effort
        self.newSession = newSession
    }
}

public enum TurnDelta: Equatable, Sendable {
    case thought(String)
    case text(String)
}

/// Receives streamed output, in order, on a background queue. All deltas of a turn arrive before
/// `sendTurn` returns. To read them as a stream, yield into an `AsyncStream` continuation and finish it
/// after `sendTurn`.
public typealias DeltaSink = @Sendable (TurnDelta) -> Void

public struct TurnResponse: Equatable, Sendable {
    public var rawText: String
    public var thoughts: String
    public var elapsedMs: UInt64

    public init(rawText: String, thoughts: String, elapsedMs: UInt64) {
        self.rawText = rawText
        self.thoughts = thoughts
        self.elapsedMs = elapsedMs
    }
}

/// Capabilities advertised by a provider transport (EVA2.md §3).
public struct ProviderCapabilities: Codable, Equatable, Sendable {
    /// Whether this provider reliably streams ordered text/action tokens incrementally.
    public var supportsStreamingActions: Bool
    /// Whether this provider can run background sidecar compaction without interrupting the main turn.
    public var supportsSidecarCompaction: Bool
    /// Whether the provider keeps a warm persistent process/HTTP pool across turns.
    public var supportsPersistentSession: Bool

    public init(supportsStreamingActions: Bool, supportsSidecarCompaction: Bool, supportsPersistentSession: Bool) {
        self.supportsStreamingActions = supportsStreamingActions
        self.supportsSidecarCompaction = supportsSidecarCompaction
        self.supportsPersistentSession = supportsPersistentSession
    }

    enum CodingKeys: String, CodingKey {
        case supportsStreamingActions = "supports_streaming_actions"
        case supportsSidecarCompaction = "supports_sidecar_compaction"
        case supportsPersistentSession = "supports_persistent_session"
    }

    public static func forKind(_ kind: ProviderKind) -> ProviderCapabilities {
        let (streaming, sidecar, persistent) = switch kind {
        case .antigravity, .cursor, .kiro, .openCode, .openAiByok, .anthropicByok, .geminiByok: (true, true, true)
        case .codex, .claude: (true, false, true)
        case .grok, .pi: (false, false, false)
        }
        return ProviderCapabilities(
            supportsStreamingActions: streaming, supportsSidecarCompaction: sidecar,
            supportsPersistentSession: persistent)
    }
}
