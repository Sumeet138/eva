import Foundation

public enum VerificationState: String, Codable, Sendable {
    case executed, checking, verified, blocked, uncertain

    public var label: String { rawValue }
}

/// Structured milestone latencies and execution counters tracked on every run and Arena replay.
public struct RunMetrics: Codable, Equatable, Sendable {
    public var speechOnsetMs: UInt64?
    public var firstIntentMs: UInt64?
    public var finalTranscriptMs: UInt64?
    public var readinessMs: UInt64?
    public var firstOutputMs: UInt64?
    public var firstValidCommandMs: UInt64?
    public var firstDispatchMs: UInt64?
    public var firstEffectMs: UInt64?
    public var executionMs: UInt64?
    public var verificationMs: UInt64?
    public var cancelAckMs: UInt64?
    public var modelCalls = 0
    public var localActions = 0
    public var streamedActions = 0
    public var screenshotBytes: UInt64 = 0
    public var staleRejected = 0
    public var duplicateRejected = 0
    public var startedBeforeSpeechEnd = false
    public var verificationState: VerificationState = .executed

    public init() {}

    enum CodingKeys: String, CodingKey {
        case speechOnsetMs = "speech_onset_ms"
        case firstIntentMs = "first_intent_ms"
        case finalTranscriptMs = "final_transcript_ms"
        case readinessMs = "readiness_ms"
        case firstOutputMs = "first_output_ms"
        case firstValidCommandMs = "first_valid_command_ms"
        case firstDispatchMs = "first_dispatch_ms"
        case firstEffectMs = "first_effect_ms"
        case executionMs = "execution_ms"
        case verificationMs = "verification_ms"
        case cancelAckMs = "cancel_ack_ms"
        case modelCalls = "model_calls"
        case localActions = "local_actions"
        case streamedActions = "streamed_actions"
        case screenshotBytes = "screenshot_bytes"
        case staleRejected = "stale_rejected"
        case duplicateRejected = "duplicate_rejected"
        case startedBeforeSpeechEnd = "started_before_speech_end"
        case verificationState = "verification_state"
    }

    // Encoding is synthesized: unset timings are left out.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        speechOnsetMs = try c.decodeIfPresent(UInt64.self, forKey: .speechOnsetMs)
        firstIntentMs = try c.decodeIfPresent(UInt64.self, forKey: .firstIntentMs)
        finalTranscriptMs = try c.decodeIfPresent(UInt64.self, forKey: .finalTranscriptMs)
        readinessMs = try c.decodeIfPresent(UInt64.self, forKey: .readinessMs)
        firstOutputMs = try c.decodeIfPresent(UInt64.self, forKey: .firstOutputMs)
        firstValidCommandMs = try c.decodeIfPresent(UInt64.self, forKey: .firstValidCommandMs)
        firstDispatchMs = try c.decodeIfPresent(UInt64.self, forKey: .firstDispatchMs)
        firstEffectMs = try c.decodeIfPresent(UInt64.self, forKey: .firstEffectMs)
        executionMs = try c.decodeIfPresent(UInt64.self, forKey: .executionMs)
        verificationMs = try c.decodeIfPresent(UInt64.self, forKey: .verificationMs)
        cancelAckMs = try c.decodeIfPresent(UInt64.self, forKey: .cancelAckMs)
        modelCalls = try c.decodeCount(.modelCalls, default: 0)
        localActions = try c.decodeCount(.localActions, default: 0)
        streamedActions = try c.decodeCount(.streamedActions, default: 0)
        screenshotBytes = try c.decode(.screenshotBytes, default: 0)
        staleRejected = try c.decodeCount(.staleRejected, default: 0)
        duplicateRejected = try c.decodeCount(.duplicateRejected, default: 0)
        startedBeforeSpeechEnd = try c.decode(.startedBeforeSpeechEnd, default: false)
        verificationState = try c.decode(.verificationState, default: .executed)
    }

    public var hasAnyTiming: Bool {
        [readinessMs, firstDispatchMs, firstEffectMs, executionMs, verificationMs, cancelAckMs]
            .contains { $0 != nil } || modelCalls > 0 || localActions > 0 || streamedActions > 0
    }
}

/// Summary percentiles computed across repeated Eva Arena benchmark trials.
public struct LatencyStats: Codable, Equatable, Sendable {
    public var count = 0
    public var minMs: UInt64 = 0
    public var p50Ms: UInt64 = 0
    public var p95Ms: UInt64 = 0
    public var maxMs: UInt64 = 0

    public init() {}

    enum CodingKeys: String, CodingKey {
        case count
        case minMs = "min_ms"
        case p50Ms = "p50_ms"
        case p95Ms = "p95_ms"
        case maxMs = "max_ms"
    }

    /// `nil` when there are no samples.
    public init?(samples: [UInt64]) {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let n = sorted.count
        func percentile(_ p: Int) -> UInt64 { sorted[min(max((n * p + 99) / 100 - 1, 0), n - 1)] }
        count = n
        minMs = sorted[0]
        p50Ms = percentile(50)
        p95Ms = percentile(95)
        maxMs = sorted[n - 1]
    }
}

public enum TraceEventKind: String, Codable, Sendable {
    case runStarted = "run_started"
    case contextHandoff = "context_handoff"
    case readinessCheck = "readiness_check"
    case localDecision = "local_decision"
    case userUtterance = "user_utterance"
    case wordSteer = "word_steer"
    case domChangeSteer = "dom_change_steer"
    case domSnapshot = "dom_snapshot"
    case modelThought = "model_thought"
    case streamAction = "stream_action"
    case toolCall = "tool_call"
    case toolResult = "tool_result"
    case verification
    case lensSelection = "lens_selection"
    case statusUpdate = "status_update"
    case error
    case runCompleted = "run_completed"
    case runCancelled = "run_cancelled"

    /// The debug form shown in exports, for example `ToolCall`.
    public var debugName: String { rawValue.split(separator: "_").map(\.capitalized).joined() }
}

public struct TraceEvent: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var step: Int
    public var kind: TraceEventKind
    public var title: String
    public var content: String
    public var toolName: String?
    public var toolArgs: JSONValue?
    public var durationMs: UInt64?
    public var timestamp: Date

    public init(step: Int, kind: TraceEventKind, title: String, content: String) {
        id = UUID().hyphenated
        self.step = step
        self.kind = kind
        self.title = title
        self.content = content
        timestamp = Date()
    }

    enum CodingKeys: String, CodingKey {
        case id, step, kind, title, content
        case toolName = "tool_name"
        case toolArgs = "tool_args"
        case durationMs = "duration_ms"
        case timestamp
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        step = try c.decodeCount(.step)
        kind = try c.decode(TraceEventKind.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        content = try c.decode(String.self, forKey: .content)
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        toolArgs = try c.decodeIfPresent(JSONValue.self, forKey: .toolArgs)
        durationMs = try c.decodeIfPresent(UInt64.self, forKey: .durationMs)
        timestamp = try c.decodeTimestamp(.timestamp)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(step, forKey: .step)
        try c.encode(kind, forKey: .kind)
        try c.encode(title, forKey: .title)
        try c.encode(content, forKey: .content)
        try c.encodeIfPresent(toolName, forKey: .toolName)
        try c.encodeIfPresent(toolArgs, forKey: .toolArgs)
        try c.encodeIfPresent(durationMs, forKey: .durationMs)
        try c.encode(Timestamp.string(timestamp), forKey: .timestamp)
    }

    public func withDuration(_ ms: UInt64) -> TraceEvent {
        var copy = self
        copy.durationMs = ms
        return copy
    }

    public func withTool(_ name: String, args: JSONValue) -> TraceEvent {
        var copy = self
        copy.toolName = name
        copy.toolArgs = args
        return copy
    }

    public func toMarkdown() -> String {
        var out = "### [Step \(step)] \(title) (\(kind.debugName))\n- Time: `\(Timestamp.clockMillis(timestamp))`\n"
        if let durationMs { out += "- Duration: `\(durationMs) ms`\n" }
        if let toolName { out += "- Tool: `\(toolName)`\n" }
        if let toolArgs { out += "```json\n\(toolArgs.prettyString)\n```\n" }
        let body = content.trimmed()
        if !body.isEmpty { out += "\n\(body)\n" }
        return out
    }
}

public struct RunTrace: Codable, Equatable, Identifiable, Sendable {
    public var runId: String
    public var goal: String
    public var provider: String
    public var model: String
    public var reasoningEffort: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var totalMs: UInt64?
    public var success: Bool?
    public var summary: String?
    public var metrics = RunMetrics()
    public var events: [TraceEvent] = []

    public var id: String { runId }

    public init(goal: String, provider: String, model: String, reasoningEffort: String) {
        runId = UUID().hyphenated
        self.goal = goal
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
        startedAt = Date()
    }

    enum CodingKeys: String, CodingKey {
        case runId = "run_id"
        case goal, provider, model
        case reasoningEffort = "reasoning_effort"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case totalMs = "total_ms"
        case success, summary, metrics, events
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runId = try c.decode(String.self, forKey: .runId)
        goal = try c.decode(String.self, forKey: .goal)
        provider = try c.decode(String.self, forKey: .provider)
        model = try c.decode(String.self, forKey: .model)
        reasoningEffort = try c.decode(String.self, forKey: .reasoningEffort)
        startedAt = try c.decodeTimestamp(.startedAt)
        finishedAt = try c.decodeTimestampIfPresent(.finishedAt)
        totalMs = try c.decodeIfPresent(UInt64.self, forKey: .totalMs)
        success = try c.decodeIfPresent(Bool.self, forKey: .success)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        metrics = try c.decode(.metrics, default: RunMetrics())
        events = try c.decode([TraceEvent].self, forKey: .events)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(runId, forKey: .runId)
        try c.encode(goal, forKey: .goal)
        try c.encode(provider, forKey: .provider)
        try c.encode(model, forKey: .model)
        try c.encode(reasoningEffort, forKey: .reasoningEffort)
        try c.encode(Timestamp.string(startedAt), forKey: .startedAt)
        // Written as null when unset.
        try c.encode(finishedAt.map { Timestamp.string($0) }, forKey: .finishedAt)
        try c.encode(totalMs, forKey: .totalMs)
        try c.encode(success, forKey: .success)
        try c.encode(summary, forKey: .summary)
        try c.encode(metrics, forKey: .metrics)
        try c.encode(events, forKey: .events)
    }

    public func toMarkdown() -> String {
        var out = """
            # Eva Run Trace

            - **Run ID**: `\(runId)`
            - **Goal**: \(goal)
            - **Model**: `\(provider) / \(model) (\(reasoningEffort))`
            - **Started**: `\(Timestamp.string(startedAt, suffix: "+00:00"))`

            """
        if let totalMs { out += "- **Total Duration**: `\(totalMs) ms`\n" }
        if let success { out += "- **Outcome**: \(success ? "SUCCESS" : "FAILED")\n" }
        if let summary { out += "- **Summary**: \(summary)\n" }
        if metrics.hasAnyTiming {
            let m = metrics
            let timings: [(String, UInt64?)] = [
                ("readiness", m.readinessMs), ("first_output", m.firstOutputMs), ("first_cmd", m.firstValidCommandMs),
                ("first_dispatch", m.firstDispatchMs), ("first_effect", m.firstEffectMs), ("exec", m.executionMs),
                ("verify", m.verificationMs), ("cancel_ack", m.cancelAckMs),
            ]
            var parts = timings.compactMap { name, ms in ms.map { "\(name)=\($0)ms" } }
            parts.append("calls=\(m.modelCalls)")
            if m.localActions > 0 { parts.append("local=\(m.localActions)") }
            if m.streamedActions > 0 { parts.append("streamed=\(m.streamedActions)") }
            if m.screenshotBytes > 0 { parts.append("screenshots=\(m.screenshotBytes)B") }
            if m.startedBeforeSpeechEnd { parts.append("pre_speech_end=true") }
            parts.append("state=\(m.verificationState.label)")
            out += "- **Metrics**: `\(parts.joined(separator: " | "))`\n"
        }
        out += "\n---\n\n"
        for event in events { out += event.toMarkdown() + "\n" }
        return out
    }

    public func toJsonPretty() -> String { (try? prettyJSON()) ?? "{}" }
}

/// The last 50 runs in memory. Share one instance.
public final class TraceStore: @unchecked Sendable {
    public typealias Update = (runId: String, event: TraceEvent)

    private let lock = NSLock()
    private var stored: [RunTrace] = []
    private let tx = BroadcastSender<Update>(capacity: 512)
    private let logDirectory: URL?

    public static func defaultLogDirectory() -> URL {
        AppConfig.configPath().deletingLastPathComponent().appending(path: "logs", directoryHint: .isDirectory)
    }

    /// Writes `latest-trace.md` to `logDirectory`. Tests pass `nil` to write nothing.
    public init(logDirectory: URL? = TraceStore.defaultLogDirectory()) { self.logDirectory = logDirectory }

    public func subscribe() -> BroadcastReceiver<Update> { tx.subscribe() }

    @discardableResult
    public func startRun(_ trace: RunTrace) -> String {
        lock.withLock {
            stored.append(trace)
            if stored.count > 50 { stored.removeFirst(stored.count - 50) }
        }
        return trace.runId
    }

    /// Call with the lock held.
    private func edit<T>(_ runId: String, _ change: (inout RunTrace) -> T) -> T? {
        stored.lastIndex { $0.runId == runId }.map { change(&stored[$0]) }
    }

    /// Resume the active continuous session trace (even after Stop/Cancel or model switches),
    /// accumulating active work time while keeping all prior steps in one single conversation.
    /// Returns the next step, or `nil` when `id` is not the latest run.
    public func resume(_ id: String, goal: String) -> Int? {
        lock.withLock {
            guard stored.last?.runId == id else { return nil }
            return edit(id) { run in
                run.finishedAt = nil
                run.success = nil
                run.summary = nil
                run.goal = goal
                return run.events.last.map { $0.step + 1 } ?? 0
            }
        }
    }

    public func updateModelInfo(_ id: String, provider: String, model: String, effort: String) {
        lock.withLock {
            _ = edit(id) { run in
                run.provider = provider
                run.model = model
                run.reasoningEffort = effort
            }
        }
    }

    public func pushEvent(_ runId: String, _ event: TraceEvent) {
        let flush = logDirectory != nil && [.runStarted, .toolResult, .error].contains(event.kind)
        let exported = lock.withLock {
            edit(runId) { run -> String? in
                run.events.append(event)
                return flush ? run.toMarkdown() : nil
            }
        }
        tx.send((runId, event))
        if let markdown = exported ?? nil { writeLatestTrace(markdown) }
    }

    private func writeLatestTrace(_ markdown: String) {
        guard let logDirectory, (try? logDirectory.createDirectories()) != nil else { return }
        try? logDirectory.file("latest-trace.md").writeText(markdown)
    }

    public func updateGoal(_ runId: String, _ goal: String) {
        lock.withLock { _ = edit(runId) { $0.goal = goal } }
    }

    /// `update` runs under the store's lock, so it must not call the store.
    public func updateMetrics(_ runId: String, _ update: (inout RunMetrics) -> Void) {
        lock.withLock { _ = edit(runId) { update(&$0.metrics) } }
    }

    public func finishRun(_ runId: String, success: Bool, summary: String) {
        let exported = lock.withLock {
            edit(runId) { run -> String in
                let now = Date()
                run.finishedAt = now
                let start = run.events.last { $0.kind == .runStarted }?.timestamp ?? run.startedAt
                run.totalMs = (run.totalMs ?? 0) + UInt64(max(0, now.timeIntervalSince(start) * 1000))
                run.success = success
                run.summary = summary
                return run.toMarkdown()
            }
        }
        if let exported { writeLatestTrace(exported) }
    }

    /// Oldest first.
    public func runs() -> [RunTrace] { lock.withLock { stored } }

    public func latestRun() -> RunTrace? { lock.withLock { stored.last } }

    public func getRun(_ runId: String) -> RunTrace? { lock.withLock { stored.last { $0.runId == runId } } }
}
