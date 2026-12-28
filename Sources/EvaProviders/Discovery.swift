import EvaCore
import Foundation

/// Returns a clean environment for spawning vendor CLIs so we NEVER touch T3 Code's live userdata
/// or inherit stale Antigravity/SSH env vars.
public func cleanProviderEnv() -> [String: String] {
    var env = ProcessInfo.processInfo.environment.filter { name, _ in
        let u = name.uppercased()
        return !(["GEMINI_HOME", "SSH_CONNECTION", "BROWSER", "ELECTRON_RUN_AS_NODE"].contains(u)
            || u.startsWith("AGY_ACP_") || u.startsWith("AGY_CLI_FORCE") || u.startsWith("ANTIGRAVITY_"))
    }
    // Apps opened from Finder get a bare PATH, but npm launchers must find `node`.
    let dirs = searchDirs()
    if !dirs.contains(where: { $0.containsText(":") }) { env["PATH"] = dirs.joined(separator: ":") }
    env["NO_COLOR"] = "1"
    env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
    // Do NOT inject OPENCODE_CONFIG_CONTENT={"permission":{"*":"deny"}} — OpenCode flags
    // that override as headless API abuse and returns false `provider.free-limit` errors;
    // WarmAcpClient already rejects `session/request_permission` cleanly over JSON-RPC.
    env.removeValue(forKey: "OPENCODE_CONFIG_CONTENT")
    return env
}

/// Profile names are display-only. A generated UUID selects the same private
/// CLI directory for sign-in, model discovery, account status, and inference.
public func accountEnv(_ kind: ProviderKind, id: UUID?) throws -> [String: String] {
    guard let id else { return cleanProviderEnv() }
    let accounts = AppConfig.configPath().deletingLastPathComponent().appending(path: "accounts")
    return try accountEnv(kind, id: id, accounts: accounts)
}

func accountEnv(_ kind: ProviderKind, id: UUID, accounts: URL) throws -> [String: String] {
    let home: String
    switch kind {
    case .codex: home = "CODEX_HOME"
    case .claude: home = "CLAUDE_CONFIG_DIR"
    case .antigravity: home = "GEMINI_HOME"
    default: throw EvaError("This CLI does not support separate account directories")
    }
    let dir = accounts.appending(path: kind.id).appending(path: id.hyphenated, directoryHint: .notDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let replaced: Set = [
        home, "OPENAI_API_KEY", "CODEX_API_KEY", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_TOKEN", "GOOGLE_API_KEY", "GEMINI_API_KEY",
    ]
    var env = cleanProviderEnv().filter { name, _ in
        !replaced.contains { $0.equalsIgnoringASCIICase(name) }
    }
    env[home] = dir.path
    if kind == .antigravity {
        env["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
        env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
    }
    return env
}

public func commandForProvider(_ kind: ProviderKind) -> String {
    switch kind {
    case .antigravity: "agy"
    case .codex: "codex"
    case .claude: "claude"
    case .cursor: "cursor-agent"
    case .openCode: "opencode"
    case .grok: "grok"
    case .kiro: "kiro-cli"
    case .pi: "pi"
    case .openAiByok, .anthropicByok, .geminiByok: "http"
    }
}

public func loginCommandForProvider(_ kind: ProviderKind) -> String {
    switch kind {
    case .antigravity: "agy login"
    case .codex: "codex login"
    case .claude: "claude auth login"
    case .cursor: "cursor-agent login"
    case .openCode: "opencode auth login"
    case .grok: "grok login"
    case .kiro: "kiro-cli login"
    case .pi: "pi login"
    case .openAiByok: "Set OpenAI API key in Settings"
    case .anthropicByok: "Set Anthropic API key in Settings"
    case .geminiByok: "Set Gemini API key in Settings"
    }
}

public func protocolForProvider(_ kind: ProviderKind) -> String {
    switch kind {
    case .antigravity, .cursor, .kiro, .openCode: "acp"
    case .codex: "codex app-server"
    case .claude: "claude stream-json"
    case .grok: "grok-session"
    case .pi: "pi-cli"
    case .openAiByok, .anthropicByok, .geminiByok: "byok-http-sse"
    }
}

private let effort3 = ["low", "medium", "high"]
private let effort4 = ["low", "medium", "high", "xhigh"]

public func fallbackModels(_ kind: ProviderKind) -> [ModelInfo] {
    func model(_ id: String, _ name: String, _ description: String = "", _ efforts: [String] = []) -> ModelInfo {
        ModelInfo(id: id, name: name, description: description, supportedEfforts: efforts)
    }
    switch kind {
    case .antigravity:
        return [
            model("gemini-helium", "Gemini Helium", "Fast default", effort4),
            model("gemini-4-neon", "Gemini Neon", "Balanced reasoning", effort4),
            model("gemini-4-carbon", "Gemini Carbon", "Deep reasoning", effort3),
            model("gemini-4-hydrogen", "Gemini Hydrogen", "Lightweight", effort4),
            model("gemini-pro-orchestrator-neon", "Orchestrator (Neon)", "Multi-step orchestrator"),
            model("gemini-pro-orchestrator", "Orchestrator (Carbon)", "Multi-step orchestrator"),
            model("claude-sonnet-5-6", "Claude Sonnet 5.6", "", effort4),
            model("claude-opus-5-6", "Claude Opus 5.6", "", effort4),
            model("claude-sonnet-5-5", "Claude Sonnet 5.5", "", effort3),
            model("claude-opus-5-5", "Claude Opus 5.5", "", effort3),
        ]
    case .codex:
        return [
            model("gpt-6.3-astra", "GPT-6.3-Astra", "Latest Codex flagship", effort4),
            model("gpt-6.2-astra", "GPT-6.2-Astra", "", effort4),
            model("gpt-6.2-sol", "GPT-6.2-Sol", "", effort4),
            model("gpt-6.1-terra", "GPT-6.1 Terra", "", effort4),
            model("gpt-6.1-sol", "GPT-6.1-Sol", "", effort4),
            model("gpt-6-astra", "GPT-6-Astra", "", effort4),
            model("gpt-6-sol", "GPT-6-Sol", "", effort4),
            model("gpt-6-luna", "GPT-6-Luna", "", effort4),
            model("gpt-5.6-luna", "GPT-5.6-Luna", "", effort4),
        ]
    case .claude:
        return [
            model("claude-opus-5-6", "Claude Opus 5.6", "Flagship reasoning", effort4),
            model("claude-sonnet-5-6", "Claude Sonnet 5.6", "Fast balanced flagship", effort4),
            model("claude-fable-5-2", "Claude Fable 5.2", "Deep synthesis & agents", effort4),
            model("claude-haiku-5-5", "Claude Haiku 5.5", "Ultra-fast low latency", effort4),
            model("claude-opus-5-5", "Claude Opus 5.5", "", effort4),
            model("claude-sonnet-5-5", "Claude Sonnet 5.5", "", effort4),
            model("claude-fable-5-1", "Claude Fable 5.1", "", effort4),
            model("claude-sonnet-4-6", "Claude Sonnet 4.6", "", effort3),
        ]
    case .cursor:
        return [model("auto", "Auto"), model("sonnet-4.5", "Sonnet 4.5")]
    case .openCode:
        var models = readOpencodePreferredModels().prefix(8).map { model($0, $0, "Recent OpenCode model") }
        for (id, name) in [
            ("opencode/deepseek-v4.1-flash-free", "DeepSeek V4.1 Flash Free"),
            ("opencode-go/deepseek-v4.1-flash", "DeepSeek V4.1 Flash (Go)"),
            ("opencode-go/deepseek-v4.1-flash-fast", "DeepSeek V4.1 Flash Fast (Go)"),
            ("opencode/big-pickle", "Big Pickle"),
        ] where !models.contains(where: { $0.id == id }) {
            models.append(model(id, name, "", ["low", "high"]))
        }
        return models
    case .grok:
        return [model("grok-4.7", "Grok 4.7"), model("grok-4.6", "Grok 4.6")]
    case .kiro:
        return [model("auto", "Auto"), model("claude-haiku-4.5", "Claude Haiku 4.5")]
    case .pi:
        return [model("default", "Default", "", effort3)]
    case .openAiByok:
        return [
            model("gpt-5.4-mini", "GPT-5.4 Mini", "Fast multimodal"),
            model("gpt-5.4", "GPT-5.4"),
            model("gpt-4.1-mini", "GPT-4.1 Mini"),
            model("gpt-4.1", "GPT-4.1"),
            model("gpt-4o-mini", "GPT-4o Mini"),
        ]
    case .anthropicByok:
        return [
            model("claude-opus-5-6", "Claude Opus 5.6"),
            model("claude-sonnet-5-6", "Claude Sonnet 5.6"),
            model("claude-fable-5-2", "Claude Fable 5.2"),
            model("claude-haiku-5-5", "Claude Haiku 5.5"),
            model("claude-opus-5-5", "Claude Opus 5.5"),
            model("claude-sonnet-5-5", "Claude Sonnet 5.5"),
            model("claude-sonnet-4-6", "Claude Sonnet 4.6"),
        ]
    case .geminiByok:
        return [model("gemini-2.5-flash", "Gemini 2.5 Flash"), model("gemini-2.5-pro", "Gemini 2.5 Pro")]
    }
}

// MARK: Finding executables

func isUsableCandidate(_ path: String) -> Bool {
    var info = stat()
    return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o111 != 0
}

/// `PATH`, then well-known per-user install folders.
private func searchDirs() -> [String] {
    var dirs: [String] = []
    if let path = getenv("PATH") {
        dirs = String(cString: path).utf8.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
    }
    func withoutEndSlash(_ dir: String) -> String { dir == "/" ? dir : dir.trimmingEndSlashes }
    var seen = Set(dirs.map(withoutEndSlash))
    for dir in installDirs() where seen.insert(dir).inserted { dirs.append(dir) }
    return dirs
}

func installDirs() -> [String] {
    var dirs = ["/opt/homebrew/bin", "/usr/local/bin"]
    guard let home = Paths.homeDir()?.path.trimmingEndSlashes else { return dirs }
    dirs += [
        ".gemini/bin", ".local/bin", ".grok/bin", ".opencode/bin", ".bun/bin", ".volta/bin", ".npm-global/bin",
    ].map { "\(home)/\($0)" }
    let nvm = "\(home)/.nvm/versions/node"
    let versions = (try? FileManager.default.contentsOfDirectory(atPath: nvm)) ?? []
    return dirs + versions.map { "\(nvm)/\($0)/bin" }
}

public func resolveExecutable(_ command: String) -> URL? {
    if command == "http" { return nil }
    return searchDirs().lazy
        .map { $0.isEmpty ? command : $0.endsWith("/") ? $0 + command : "\($0)/\(command)" }
        .first(where: isUsableCandidate)
        .map { URL(filePath: $0, directoryHint: .notDirectory) }
}

/// The executable with its arguments, not started.
public func spawnCliCommand(_ exe: URL, _ args: [String]) -> Process {
    let process = Process()
    process.executableURL = exe
    process.arguments = args
    return process
}

// MARK: Accounts

/// `nil` for unsupported probes, timeouts and unrecognized CLI errors.
public func signedIn(_ kind: ProviderKind, path: URL, id: UUID?) async -> Bool? {
    await loginInfo(kind, path: path, id: id)?.signedIn
}

public func loginInfo(_ kind: ProviderKind, path: URL, id: UUID?) async -> (signedIn: Bool, email: String?)? {
    let args: [String]
    switch kind {
    case .antigravity: args = ["login", "--status"]
    case .codex: args = ["login", "status"]
    case .claude: args = ["auth", "status"]
    default: return nil
    }
    let out = Locked<[String]>([])
    let err = Locked<[String]>([])
    guard let env = try? accountEnv(kind, id: id),
          let child = try? ChildProcess(
            exe: path, args: args, env: env, cwd: FileManager.default.temporaryDirectory, stdin: false,
            onLine: { line, _ in out.with { $0.append(line) } },
            onErrorLine: { line, _ in err.with { $0.append(line) } })
    else { return nil }
    defer { child.kill() }
    let status = try? await withTimeout(.seconds(6)) {
        try await child.outputEnd.value()
        return try await child.exit.value()
    }
    switch status {
    case .code(0)?:
        let email = kind == .antigravity ? signedInEmail(out.with { $0 }) ?? signedInEmail(err.with { $0 }) : nil
        return (true, email)
    case .code(1)?: return (false, nil)
    default: return nil
    }
}

private func signedInEmail(_ lines: [String]) -> String? {
    guard let rest = lines.lazy.compactMap({ $0.trimmed().strippingPrefix("Signed in as ").map(String.init) }).first,
          let email = rest.splitWhitespace().first,
          email.containsText("@"), email.utf8.count <= 254,
          !email.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
    else { return nil }
    return email
}

// MARK: Discovery

public func discoverProvider(_ kind: ProviderKind, liveDiscover: Bool) async -> ProviderStatus {
    await discoverAccount(kind, liveDiscover: liveDiscover, id: AppConfig.load().accountId(kind))
}

/// All providers, in the order of `ProviderKind.all`.
public func probeAllProviders(liveDiscover: Bool) async -> [ProviderStatus] {
    let config = AppConfig.load()
    return await withTaskGroup(of: (Int, ProviderStatus).self) { group in
        for (i, kind) in ProviderKind.all.enumerated() {
            let id = config.accountId(kind)
            group.addTask { (i, await discoverAccount(kind, liveDiscover: liveDiscover, id: id)) }
        }
        var found: [(Int, ProviderStatus)] = []
        for await status in group { found.append(status) }
        return found.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

private func discoverAccount(_ kind: ProviderKind, liveDiscover: Bool, id: UUID?) async -> ProviderStatus {
    let command = commandForProvider(kind)
    let exe = resolveExecutable(command)
    var login: (signedIn: Bool, email: String?)?
    if let exe { login = await loginInfo(kind, path: exe, id: id) }

    let effortLevels: [String] = switch kind {
    case .antigravity, .codex, .claude, .grok, .openAiByok, .geminiByok: effort4
    case .openCode, .pi: effort3
    case .cursor, .kiro, .anthropicByok: []
    }

    var models = fallbackModels(kind)
    var source = "presets"
    if liveDiscover, !kind.isByok, login?.signedIn != false, let exe,
       let live = await probeLiveModels(kind, exe: exe, id: id), !live.isEmpty {
        models = live
        source = "CLI"
    }

    return ProviderStatus(
        kind: kind, id: kind.id, label: kind.displayName, shortLabel: kind.shortName, command: command,
        executablePath: exe?.path, installed: kind.isByok || exe != nil, signedIn: login?.signedIn,
        accountEmail: login?.email, loginCommand: loginCommandForProvider(kind), transport: protocolForProvider(kind),
        supportsEffort: !effortLevels.isEmpty, effortLevels: effortLevels,
        supportsVision: ![.grok, .kiro, .pi].contains(kind), models: models, source: source)
}

private func probeLiveModels(_ kind: ProviderKind, exe: URL, id: UUID?) async -> [ModelInfo]? {
    guard let env = try? accountEnv(kind, id: id) else { return nil }
    switch kind {
    case .antigravity, .openCode, .cursor, .kiro: return await probeAcpModels(kind, exe: exe, env: env)
    case .codex: return await probeCodexModels(exe: exe, env: env)
    default: return nil
    }
}

/// A short-lived JSON-RPC process that only answers our own requests.
private final class ProbeProcess: Sendable {
    let child: ChildProcess
    private let pending: PendingCalls

    init(exe: URL, args: [String], env: [String: String]) throws {
        let pending = PendingCalls()
        self.pending = pending
        child = try ChildProcess(
            exe: exe, args: args, env: env, cwd: FileManager.default.temporaryDirectory,
            onLine: { line, _ in
                guard let msg = StrictJSON.parse(line.trimmed()), msg["method"] == nil,
                      let id = msg["id"]?.uintValue, let call = pending.remove(id) else { return }
                if let error = msg["error"] {
                    call.resolve(.failure(EvaError("RPC error: \(error.jsonString)")))
                } else {
                    call.resolve(.success(msg["result"] ?? .null))
                }
            },
            onEnd: { pending.close(EvaError("RPC stream closed before response")) })
    }

    func call(_ payload: JSONValue) async throws -> JSONValue {
        let promise = pending.add(payload["id"]?.uintValue ?? 0)
        try await child.write(payload.jsonString + "\n")
        return try await promise.value()
    }
}

let acpInitializeParams: JSONValue = [
    "protocolVersion": 1,
    "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false]],
    "clientInfo": ["name": "Eva-Computer", "title": "Eva-Computer", "version": "0.1.0"],
]

func probeAcpModels(_ kind: ProviderKind, exe: URL, env: [String: String]) async -> [ModelInfo]? {
    guard let probe = try? ProbeProcess(exe: exe, args: ["acp"], env: env) else { return nil }
    defer { probe.child.kill() }
    return try? await withTimeout(.seconds(12)) {
        func call(_ id: Int64, _ method: String, _ params: JSONValue) async throws -> JSONValue {
            try await probe.call(["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": params])
        }
        _ = try await call(1, "initialize", acpInitializeParams)
        if kind == .antigravity { _ = try await call(2, "authenticate", ["methodId": "oauth-personal"]) }
        let cwd = FileManager.default.temporaryDirectory.path
        let session = try await call(3, "session/new", ["cwd": .string(cwd), "mcpServers": []])
        let models = parseAcpSessionModels(session)
        return kind == .openCode
            ? prioritizeOpencodeModels(models, preferred: readOpencodePreferredModels()) : models
    }
}

func probeCodexModels(exe: URL, env: [String: String]) async -> [ModelInfo]? {
    guard let probe = try? ProbeProcess(exe: exe, args: ["app-server", "--listen", "stdio://"], env: env)
    else { return nil }
    defer { probe.child.kill() }
    return try? await withTimeout(.seconds(10)) {
        _ = try await probe.call([
            "id": 1, "method": "initialize", "params": ["clientInfo": ["name": "eva", "version": "0.1.0"]],
        ])
        let response = try await probe.call([
            "id": 2, "method": "model/list", "params": ["limit": 100, "includeHidden": false],
        ])
        return (response["data"]?.arrayValue ?? []).compactMap { item in
            guard let id = (item["model"] ?? item["id"])?.stringValue else { return nil }
            return ModelInfo(
                id: id,
                name: (item["displayName"] ?? item["name"])?.stringValue ?? id,
                description: item["description"]?.stringValue ?? "",
                supportedEfforts: (item["supportedReasoningEfforts"]?.arrayValue ?? [])
                    .compactMap { $0["reasoningEffort"]?.stringValue }
                    .filter(effort4.contains))
        }
    }
}

// MARK: Models

/// Reads the user's configured / favorite / recently-used OpenCode models from
/// `~/.config/opencode/opencode.json` and `~/.local/state/opencode/model.json` so Eva
/// starts on the same model the user actually uses in OpenCode instead of anonymous free-tier
/// defaults that hit `provider.free-limit`.
public func readOpencodePreferredModels() -> [String] {
    Paths.homeDir().map(readOpencodePreferredModels(from:)) ?? []
}

public func readOpencodePreferredModels(from home: URL) -> [String] {
    var out: [String] = []
    func add(_ id: String) {
        let id = id.trimmed()
        if !id.isEmpty, !out.contains(id) { out.append(id) }
    }
    func json(_ path: String) -> JSONValue? {
        guard let data = try? Data(contentsOf: home.appending(path: path)),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return StrictJSON.parse(text.trimmingScalarsStart { $0 == "\u{feff}" })
    }

    // 1. Explicit default model in ~/.config/opencode/opencode.json
    if let model = json(".config/opencode/opencode.json")?["model"]?.stringValue { add(model) }

    // 2. Favorite and recent models in ~/.local/state/opencode/model.json
    if let state = json(".local/state/opencode/model.json") {
        for item in ["favorite", "recent"].flatMap({ state[$0]?.arrayValue ?? [] }) {
            if let provider = item["providerID"]?.stringValue, let model = item["modelID"]?.stringValue,
               !provider.isEmpty, !model.isEmpty {
                add("\(provider)/\(model)")
            }
        }
    }
    return out
}

private func isOpencodeAnonymousFreeModel(_ id: String) -> Bool {
    let low = id.asciiLowercased()
    return low == "opencode/big-pickle" || (low.startsWith("opencode/") && low.endsWith("-free"))
}

/// Orders OpenCode ACP models so the user's own configured/recent models and connected
/// non-free providers appear BEFORE anonymous rate-limited `opencode/*-free` models.
public func prioritizeOpencodeModels(_ models: [ModelInfo], preferred: [String]) -> [ModelInfo] {
    models.stablySorted { m in
        preferred.firstIndex(of: m.id) ?? preferred.count + (isOpencodeAnonymousFreeModel(m.id) ? 1 : 0)
    }
}

private func ordered(_ efforts: [String]) -> [String] {
    efforts.stablySorted { effort4.firstIndex(of: $0) ?? 99 }
}

extension Array {
    /// `sort_by_key`: equal keys keep their order.
    fileprivate func stablySorted(by key: (Element) -> Int) -> [Element] {
        enumerated().map { (key($1), $0, $1) }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    }
}

/// Parses ACP `session/new` into clean base model families (e.g. `gemini-helium` -> `"Gemini Helium"`)
/// paired with their exact supported reasoning effort levels (no duplicate `-low`/`-high` model entries!).
public func parseAcpSessionModels(_ session: JSONValue) -> [ModelInfo] {
    // 1. Collect per-base-model supported efforts from `models.availableModels`
    var effortsByBase: [String: [String]] = [:]
    var rawModels: [(id: String, name: String, description: String)] = []
    for item in session.at("models", "availableModels")?.arrayValue ?? [] {
        guard let id = (item["modelId"] ?? item["id"])?.stringValue else { continue }
        let (base, effort) = splitModelEffortSuffix(id)
        if let effort, !effortsByBase[base, default: []].contains(effort) {
            effortsByBase[base, default: []].append(effort)
        }
        rawModels.append((id, item["name"]?.stringValue ?? id, item["description"]?.stringValue ?? ""))
    }

    // 2. Prefer clean base models from `configOptions[category == "model"]` when exposed by ACP (e.g. agy 1.6+, OpenCode 2.6+)
    if let options = session["configOptions"]?.arrayValue {
        // Also pick up global `thought_level` / `effort` options when exposed (e.g. OpenCode 2.6.7).
        var globalEfforts: [String] = []
        let effortOption = options.first {
            $0["category"]?.stringValue == "thought_level" || $0["id"]?.stringValue == "effort"
        }
        for option in effortOption?["options"]?.arrayValue ?? [] {
            guard var value = option["value"]?.stringValue?.asciiLowercased() else { continue }
            if value == "max" { value = "xhigh" }
            if effort4.contains(value), !globalEfforts.contains(value) { globalEfforts.append(value) }
        }

        let modelOption = options.first {
            $0["category"]?.stringValue == "model" || $0["id"]?.stringValue == "model"
        }
        let grouped = (modelOption?["options"]?.arrayValue ?? []).compactMap { option -> ModelInfo? in
            guard let id = option["value"]?.stringValue else { return nil }
            var efforts = effortsByBase.removeValue(forKey: id) ?? []
            if efforts.isEmpty, !id.containsText("orchestrator") { efforts = globalEfforts }
            return ModelInfo(
                id: id, name: option["name"]?.stringValue ?? id,
                description: option["description"]?.stringValue ?? "", supportedEfforts: ordered(efforts))
        }
        if !grouped.isEmpty { return grouped }
    }

    // 3. Fallback: group `availableModels` by stripping effort suffixes
    var grouped: [ModelInfo] = []
    for (id, name, description) in rawModels {
        let base = splitModelEffortSuffix(id).base
        if grouped.contains(where: { $0.id == base }) { continue }
        grouped.append(ModelInfo(
            id: base, name: stripEffortParen(name), description: description,
            supportedEfforts: ordered(effortsByBase.removeValue(forKey: base) ?? [])))
    }
    return grouped
}

private func splitModelEffortSuffix(_ id: String) -> (base: String, effort: String?) {
    for effort in ["xhigh", "high", "medium", "low"] {
        if let base = id.strippingSuffix("-\(effort)") { return (String(base), effort) }
    }
    return (id, nil)
}

private func stripEffortParen(_ name: String) -> String {
    for suffix in [" (XHigh)", " (High)", " (Medium)", " (Low)"] {
        if let base = name.strippingSuffix(suffix) { return String(base) }
    }
    return name
}
