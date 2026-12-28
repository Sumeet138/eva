// The saved settings and the provider that is used when the saved one cannot work.
import EvaCore
import EvaProviders
import Foundation

enum ProviderChoice {
    static let defaultModel = "claude-haiku-5-5"

    /// Whether `kind` could answer: its command-line tool is installed, or its API key is set.
    /// Whether the tool is signed in is only known once it is asked.
    static func isUsable(_ kind: ProviderKind, _ config: AppConfig, isInstalled: (ProviderKind) -> Bool) -> Bool {
        let api = config.account(kind)?.api ?? config.byok
        switch kind {
        case .openAiByok: return !api.openaiApiKey.trimmed().isEmpty
        case .anthropicByok: return !api.anthropicApiKey.trimmed().isEmpty
        case .geminiByok: return !api.geminiApiKey.trimmed().isEmpty
        default: return isInstalled(kind)
        }
    }

    static func isInstalled(_ kind: ProviderKind) -> Bool { resolveExecutable(commandForProvider(kind)) != nil }

    /// The settings to run with. A provider that cannot work gives way to the Anthropic API when its key is set.
    static func effective(
        _ saved: AppConfig, isInstalled: (ProviderKind) -> Bool = ProviderChoice.isInstalled
    ) -> AppConfig {
        guard !isUsable(saved.provider, saved, isInstalled: isInstalled),
              isUsable(.anthropicByok, saved, isInstalled: isInstalled) else { return saved }
        var config = saved
        config.select(.anthropicByok)
        return config
    }

    /// What is missing when nothing can answer.
    static func problem(
        _ config: AppConfig, isInstalled: (ProviderKind) -> Bool = ProviderChoice.isInstalled
    ) -> String? {
        guard !isUsable(config.provider, config, isInstalled: isInstalled) else { return nil }
        let missing = config.provider.isByok
            ? "\(config.provider.displayName) has no API key." : "\(config.provider.displayName) is not installed."
        return "\(missing) Run `eva set-api-key` in Terminal to use an Anthropic API key, then open Eva again."
    }

    /// `eva run`: the command line wins over the settings.
    static func forRun(
        _ saved: AppConfig, _ options: RunOptions, isInstalled: (ProviderKind) -> Bool = ProviderChoice.isInstalled
    ) -> AppConfig {
        var config = saved
        if let provider = options.provider {
            // The saved model belongs to the saved provider.
            if provider != saved.provider { config.select(provider) }
        } else {
            config = effective(saved, isInstalled: isInstalled)
        }
        if let model = options.model { config.model = model }
        if let effort = options.effort { config.reasoningEffort = effort }
        if options.noCursor { config.animateCursor = false }
        return config
    }
}

extension AppConfig {
    /// Switches to the provider's own model: the one last used with it, else its first.
    fileprivate mutating func select(_ kind: ProviderKind) {
        let fallback = kind == .anthropicByok ? ProviderChoice.defaultModel : fallbackModels(kind).first?.id ?? "default"
        selectAccount(kind, id: accountId(kind), fallback: fallback)
    }
}

/// The settings, shared between threads.
final class Settings: @unchecked Sendable {
    private let lock = NSLock()
    private let path: URL
    private let isInstalled: (ProviderKind) -> Bool
    private var saved: AppConfig
    private var effective: AppConfig

    init(path: URL = AppConfig.configPath(), isInstalled: @escaping (ProviderKind) -> Bool = ProviderChoice.isInstalled) {
        self.path = path
        self.isInstalled = isInstalled
        saved = AppConfig.load(from: path)
        effective = ProviderChoice.effective(saved, isInstalled: isInstalled)
    }

    /// What Eva runs with. Its provider may differ from the saved one, see `ProviderChoice.effective`.
    var current: AppConfig { lock.withLock { effective } }

    /// Changes one setting now, then in the file. Only that setting is written: neither the stand-in
    /// provider nor anything read at launch replaces what is in the file.
    func change(_ edit: (inout AppConfig) -> Void) throws {
        try lock.withLock {
            edit(&saved)
            edit(&effective)
            if let data = try? Data(contentsOf: path), (try? JSONDecoder().decode(AppConfig.self, from: data)) == nil {
                // Saving would replace the user's settings and API keys with defaults.
                throw EvaError("The settings file cannot be read, so nothing was saved: \(path.path)")
            }
            var file = AppConfig.load(from: path)
            edit(&file)
            try file.save(to: path)
        }
    }
}
