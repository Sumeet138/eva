import EvaCore
import Foundation

/// Unified multi-subscription BYOS + BYOK provider engine with persistent warm sessions across
/// Antigravity/Cursor/Kiro/OpenCode (ACP), Codex (`app-server`), Claude (`stream-json`),
/// BYOK HTTP/2 SSE + prompt caching, and Grok session persistence.
///
/// Copies share all sessions. Cancelling the task that runs `sendTurn` abandons the turn;
/// `cancelInflight` also tells the provider to stop.
public struct ProviderEngine: Sendable {
    private struct Scope: Hashable, Sendable {
        var kind: ProviderKind
        var account: UUID?
    }

    fileprivate struct Startup: Sendable {
        var id: UInt64
        var kind: ProviderKind
        var label: String
    }

    fileprivate final class Startups: Sendable {
        struct State {
            var active: [Startup] = []
            var nextId: UInt64 = 1
            var notify: (@Sendable () -> Void)?
        }
        let state = Locked(State())
    }

    private struct Sessions {
        var acp: [Scope: WarmAcpClient] = [:]
        var codex: [UUID?: WarmCodexClient] = [:]
        var claude: [UUID?: WarmClaudeClient] = [:]
        var grok: [UUID?: String] = [:]
        var generations: [Scope: UInt64] = [:]
    }

    private var account: UUID?
    private let sessions = Locked(Sessions())
    private let byokClient = WarmByokClient()
    private let cliCancel = Notify()
    private let readiness = ReadinessCache()
    private var network = NetworkMonitor()
    /// Active first-time CLI cold-start entries keyed by unique guard ID so concurrent / out-of-order
    /// warm-ups or provider switches can NEVER leave a stale `"Starting …"` banner stuck!
    private let startups = Startups()

    public init() {}

    public func forAccount(_ account: UUID?) -> ProviderEngine {
        var engine = self
        engine.account = account
        return engine
    }

    /// Supply a network monitor with custom probe endpoints for isolated deployments and tests.
    public func withNetworkMonitor(_ monitor: NetworkMonitor) -> ProviderEngine {
        var engine = self
        engine.network = monitor
        return engine
    }

    public var networkMonitor: NetworkMonitor { network }

    public static func capabilities(_ kind: ProviderKind) -> ProviderCapabilities { .forKind(kind) }

    private func scope(_ kind: ProviderKind) -> Scope { Scope(kind: kind, account: account) }

    // MARK: Startup status

    /// Registers a lightweight wakeup callback invoked whenever first-time CLI cold-start status changes.
    public func setStartupNotify(_ notify: @escaping @Sendable () -> Void) {
        startups.state.with { $0.notify = notify }
    }

    /// Returns the most recent active CLI cold-start label, or `nil` once all boots finish.
    public func startupStatus() -> String? { startups.state.with { $0.active.last?.label } }

    /// Returns the active CLI cold-start label ONLY if `kind` is currently cold-booting.
    public func startupStatus(for kind: ProviderKind) -> String? {
        startups.state.with { $0.active.last { $0.kind == kind }?.label }
    }

    /// Human-friendly label shown when a local subscription CLI is booting for the first time.
    public static func cliStartupLabel(_ kind: ProviderKind) -> String? {
        switch kind {
        case .antigravity: "Starting agy acp…"
        case .codex: "Starting Codex CLI…"
        case .claude: "Starting Claude CLI…"
        case .cursor: "Starting Cursor CLI…"
        case .openCode: "Starting OpenCode CLI…"
        case .kiro: "Starting Kiro CLI…"
        case .grok: "Starting Grok CLI…"
        case .pi: "Starting Pi CLI…"
        case .openAiByok, .anthropicByok, .geminiByok: nil
        }
    }

    /// Shows a label until it is ended or released.
    final class StartupStatusGuard: Sendable {
        private let id: UInt64
        private let startups: Startups

        fileprivate init(id: UInt64, startups: Startups) {
            self.id = id
            self.startups = startups
        }

        func end() {
            let notify = startups.state.with { s -> (@Sendable () -> Void)? in
                guard let i = s.active.firstIndex(where: { $0.id == id }) else { return nil }
                s.active.remove(at: i)
                return s.notify
            }
            notify?()
        }

        deinit { end() }
    }

    func beginStartupStatus(_ kind: ProviderKind, _ label: String) -> StartupStatusGuard {
        let (id, notify) = startups.state.with { s in
            defer { s.nextId += 1 }
            s.active.append(Startup(id: s.nextId, kind: kind, label: label))
            return (s.nextId, s.notify)
        }
        notify?()
        return StartupStatusGuard(id: id, startups: startups)
    }

    /// Returns `true` if the provider already has a warm, alive persistent CLI process (or is BYOK).
    public func isCliWarm(_ kind: ProviderKind) -> Bool {
        switch kind {
        case .openAiByok, .anthropicByok, .geminiByok: true
        case .codex: sessions.with { $0.codex[account] }?.isAlive ?? false
        case .claude: sessions.with { $0.claude[account] } != nil
        case .antigravity, .cursor, .kiro, .openCode: sessions.with { $0.acp[scope(kind)] }?.isAlive ?? false
        case .grok, .pi: false
        }
    }

    // MARK: Readiness

    public func connectionGeneration(_ kind: ProviderKind) -> UInt64 {
        sessions.with { $0.generations[scope(kind)] ?? 0 }
    }

    public func readinessKey(
        _ kind: ProviderKind, byok: ByokConfig, model: String, effort: ReasoningEffort
    ) -> ReadinessKey {
        ReadinessKey(
            provider: kind, accountId: account, byok: byok, model: model, effort: effort,
            connectionGeneration: connectionGeneration(kind))
    }

    public func isReadyCached(
        _ kind: ProviderKind, byok: ByokConfig, model: String, effort: ReasoningEffort, ttl: Duration
    ) -> Bool {
        readiness.freshReady(readinessKey(kind, byok: byok, model: model, effort: effort), ttl: ttl) != nil
    }

    public func markReady(
        _ kind: ProviderKind, byok: ByokConfig, model: String, effort: ReasoningEffort, latencyMs: UInt64
    ) {
        readiness.markReady(readinessKey(kind, byok: byok, model: model, effort: effort), latencyMs: latencyMs)
    }

    public func invalidateReadiness(_ kind: ProviderKind) { readiness.invalidateAccount(kind, accountId: account) }

    /// Coalesced scoped readiness verification: reuses a fresh acknowledgement from the same
    /// session/model/endpoint/generation, coalesces concurrent checks, and holds desktop actions
    /// when readiness is unknown or fails. The error message is the provider's own text, for
    /// `diagnoseProviderError`.
    public func ensureReady(
        _ kind: ProviderKind, byok: ByokConfig, model: String, effort: ReasoningEffort, ttl: Duration,
        validateReply: @escaping @Sendable (String) -> Bool
    ) async throws -> (latencyMs: UInt64, cached: Bool) {
        if model.isBlank { throw EvaError("No model selected. Choose a model in Settings.") }
        let key = readinessKey(kind, byok: byok, model: model, effort: effort)
        return try await readiness.checkCoalesced(key, ttl: ttl) {
            let started = ContinuousClock.now
            let probe = TurnRequest(
                systemPrompt: "No tools. Respond only to this connection check.",
                prompt: #"Connection check only. No actions. Return exactly {"done":"READY"}."#,
                model: model, effort: effort, newSession: true)
            guard let reply = try await withTimeout(.seconds(18), {
                try await sendTurn(kind, byok: byok, req: probe)
            }) else {
                cancelInflight(kind)
                throw EvaError("Model check timed out.")
            }
            guard validateReply(reply.rawText) else { throw EvaError(reply.rawText) }
            return started.elapsedMs
        }
    }

    // MARK: Sessions

    public func disconnect(_ kind: ProviderKind) async {
        sessions.with { $0.generations[scope(kind), default: 0] += 1 }
        invalidateReadiness(kind)
        switch kind {
        case .openAiByok, .anthropicByok, .geminiByok: byokClient.resetSession(kind)
        case .codex: await sessions.with { $0.codex.removeValue(forKey: account) }?.shutdown()
        case .claude: await sessions.with { $0.claude.removeValue(forKey: account) }?.shutdown()
        case .grok: sessions.with { _ = $0.grok.removeValue(forKey: account) }
        default: await sessions.with { $0.acp.removeValue(forKey: scope(kind)) }?.shutdown()
        }
    }

    /// Pre-warms a persistent provider (`agy acp`, `codex app-server`, `claude stream-json`,
    /// `opencode acp`, `cursor-agent acp`, `kiro-cli acp`) AND a standby configured session/thread
    /// in the background so Turn 1 has 0ms startup overhead!
    public func warmUpSession(
        _ kind: ProviderKind, model: String, effort: ReasoningEffort, systemPrompt: String
    ) async throws {
        let boot = isCliWarm(kind) ? nil : Self.cliStartupLabel(kind).map { beginStartupStatus(kind, $0) }
        defer { boot?.end() }
        if kind == .codex {
            try await codex().prewarmSession(model: model, effort: effort, systemPrompt: systemPrompt)
        } else if kind == .claude {
            try await claude().prewarmSession(model: model, effort: effort)
        } else if isAcpProvider(kind) {
            try await acp(kind).prewarmSession(model: model, effort: effort, systemPrompt: systemPrompt)
        }
    }

    /// Pre-warms a persistent provider process in the background.
    public func warmUp(_ kind: ProviderKind) async throws {
        if kind == .codex {
            _ = try await codex()
        } else if kind == .claude {
            _ = try claude()
        } else if isAcpProvider(kind) {
            _ = try await acp(kind)
        }
    }

    /// Runs a lightweight concurrent background compaction prompt on an isolated sidecar session
    /// (ACP sidecar `sessionId` or BYOK HTTP/2 call) without blocking or interfering
    /// with the main active agent turn. Returns `nil` on providers without sidecar support.
    public func compactContext(
        _ kind: ProviderKind, byok: ByokConfig, model: String, systemPrompt: String, prompt: String
    ) async throws -> String? {
        let text: String
        if kind.isByok {
            text = try await byokClient.runSidecarPrompt(
                kind, byok: byok, model: model, effort: .low, systemPrompt: systemPrompt, prompt: prompt)
        } else if isAcpProvider(kind) {
            text = try await acp(kind).runSidecarPrompt(
                model: model, effort: .low, systemPrompt: systemPrompt, prompt: prompt)
        } else {
            return nil
        }
        return text.isBlank ? nil : text
    }

    public func sendTurn(
        _ kind: ProviderKind, byok: ByokConfig, req: TurnRequest, onDelta: DeltaSink? = nil
    ) async throws -> TurnResponse {
        if kind.isByok { return try await byokClient.sendTurn(kind, byok: byok, req: req, onDelta: onDelta) }
        var retry = req
        retry.newSession = true

        switch kind {
        case .codex:
            // Persistent warm `codex app-server` thread (5-10x faster than cold `codex exec`,
            // preserves OpenAI prompt KV-cache, streams live deltas, and supports `turn/interrupt`).
            // Cleanly falls back to `codex exec` if the installed/mock CLI lacks `app-server`.
            switch try await attempt(codex) {
            case .failure(let error):
                log.warning("Warm codex app-server unavailable (\(errorText(error))); falling back to codex exec")
            case .success(let client):
                switch try await attempt({ try await client.sendTurn(req, onDelta: onDelta) }) {
                case .success(let reply): return reply
                case .failure(let error):
                    if !client.isAlive {
                        forget(client)
                        if case .success(let fresh) = try await attempt(codex) {
                            return try await fresh.sendTurn(retry, onDelta: onDelta)
                        }
                    }
                    throw error
                }
            }

        case .claude:
            // Persistent warm `claude -p --input-format stream-json` process (0ms respawn,
            // full multi-turn KV-cache memory, native base64 vision images, live streaming).
            // Falls back cleanly to one-shot `claude -p` if stream-json is unsupported.
            if let client = try? claude() {
                switch try await attempt({ try await client.sendTurn(req, onDelta: onDelta) }) {
                case .success(let reply): return reply
                case .failure(let error):
                    log.warning("Warm Claude stream-json failed (\(errorText(error))); falling back to one-shot claude -p")
                }
            }

        case .antigravity, .cursor, .kiro, .openCode:
            // Primary ACP providers keep a warm persistent process + session
            switch try await attempt({ try await acp(kind) }) {
            case .failure(let error):
                guard kind == .openCode else { throw error }
                log.warning("Warm opencode acp unavailable (\(errorText(error))); falling back to opencode run")
            case .success(let client):
                switch try await attempt({ try await client.sendTurn(req, onDelta: onDelta) }) {
                case .success(let reply): return reply
                case .failure(let error):
                    if !client.isAlive {
                        forget(client, kind)
                        // An expired prompt already consumed its time budget. Replaying it
                        // with a fresh session hides the delay and loses the user's context.
                        if errorText(error).containsText("timed out") { throw error }
                        if case .success(let fresh) = try await attempt({ try await acp(kind) }) {
                            return try await fresh.sendTurn(retry, onDelta: onDelta)
                        }
                    }
                    throw error
                }
            }

        case .grok:
            // Grok multi-turn session persistence (`--session-id` on turn 1, `--resume` on turn 2+)
            func newSession() -> (id: String, resuming: Bool) {
                let id = UUID().hyphenated
                sessions.with { $0.grok[account] = id }
                return (id, false)
            }
            let existing = req.newSession ? nil : sessions.with { $0.grok[account] }
            guard let existing else { return try await runCli(kind, req, onDelta, session: newSession()) }
            // If resume failed (e.g. session pruned), start a fresh Grok session cleanly
            switch try await attempt({ try await runCli(kind, req, onDelta, session: (existing, true)) }) {
            case .success(let reply): return reply
            case .failure: return try await runCli(kind, req, onDelta, session: newSession())
            }

        default: break
        }
        return try await runCli(kind, req, onDelta)
    }

    private func runCli(
        _ kind: ProviderKind, _ req: TurnRequest, _ onDelta: DeltaSink?, session: (id: String, resuming: Bool)? = nil
    ) async throws -> TurnResponse {
        try await runCliTurn(
            kind, account: account, req: req, onDelta: onDelta,
            options: CliTurnOptions(resumeSession: session, cancel: cliCancel))
    }

    /// Tells the provider to stop its current turn and detaches it, without waiting.
    public func cancelInflight(_ kind: ProviderKind) {
        switch kind {
        case .openAiByok, .anthropicByok, .geminiByok:
            byokClient.cancelInflight()
            return
        case .codex: sessions.with { $0.codex[account] }?.cancelActiveTurn()
        case .claude: sessions.with { $0.claude[account] }?.cancelActiveTurn()
        default: sessions.with { $0.acp[scope(kind)] }?.cancelActiveTurn()
        }
        cliCancel.notifyWaiters()
    }

    public func shutdownAll() async {
        let old = sessions.with { s in
            defer {
                s.acp.removeAll()
                s.codex.removeAll()
                s.claude.removeAll()
            }
            return s
        }
        for client in old.acp.values { await client.shutdown() }
        for client in old.codex.values { await client.shutdown() }
        for client in old.claude.values { await client.shutdown() }
        cliCancel.notifyWaiters()
    }

    private func forget(_ client: WarmCodexClient) {
        sessions.with { if $0.codex[account] === client { $0.codex.removeValue(forKey: account) } }
    }

    private func forget(_ client: WarmAcpClient, _ kind: ProviderKind) {
        sessions.with { if $0.acp[scope(kind)] === client { $0.acp.removeValue(forKey: scope(kind)) } }
    }

    @Sendable private func codex() async throws -> WarmCodexClient {
        if let existing = sessions.with({ $0.codex[account] }), existing.isAlive { return existing }
        let boot = beginStartupStatus(.codex, Self.cliStartupLabel(.codex) ?? "Starting CLI…")
        defer { boot.end() }
        let connected = try await WarmCodexClient.connect(account: account)
        sessions.with { $0.codex[account] = connected }
        return connected
    }

    private func claude() throws -> WarmClaudeClient {
        if let existing = sessions.with({ $0.claude[account] }) { return existing }
        let boot = beginStartupStatus(.claude, Self.cliStartupLabel(.claude) ?? "Starting CLI…")
        defer { boot.end() }
        let created = try WarmClaudeClient(account: account)
        sessions.with { $0.claude[account] = created }
        return created
    }

    private func acp(_ kind: ProviderKind) async throws -> WarmAcpClient {
        if let existing = sessions.with({ $0.acp[scope(kind)] }), existing.isAlive { return existing }
        let boot = beginStartupStatus(kind, Self.cliStartupLabel(kind) ?? "Starting CLI…")
        defer { boot.end() }
        let connected = try await WarmAcpClient.connect(kind, account: account)
        sessions.with { $0.acp[scope(kind)] = connected }
        return connected
    }
}

private func isAcpProvider(_ kind: ProviderKind) -> Bool {
    [.antigravity, .cursor, .kiro, .openCode].contains(kind)
}
