import Foundation

/// Formal priority ordering so Stop and voice corrections NEVER wait behind screenshots or compaction.
/// Lower values come first.
public enum ControlPriority: UInt8, Codable, Comparable, CaseIterable, Sendable {
    case emergencyStop = 0
    case correctionOrHold = 1
    case desktopExecution = 2
    case uiaUpdate = 3
    case visualCapture = 4
    case backgroundVerify = 5
    case memoryCompaction = 6

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    private var name: String {
        switch self {
        case .emergencyStop: "EmergencyStop"
        case .correctionOrHold: "CorrectionOrHold"
        case .desktopExecution: "DesktopExecution"
        case .uiaUpdate: "UiaUpdate"
        case .visualCapture: "VisualCapture"
        case .backgroundVerify: "BackgroundVerify"
        case .memoryCompaction: "MemoryCompaction"
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let name = try c.decode(String.self)
        guard let found = Self.allCases.first(where: { $0.name == name }) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "unknown priority \(name)")
        }
        self = found
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(name)
    }
}

/// Adaptive speech/steering intent classification.
public enum SteerSignal: String, Codable, Sendable {
    case speech
    case stop
    case hold
    case prepareSession = "prepare_session"
    case directLocal = "direct_local"
    case appendDependency = "append_dependency"
    case parallelPrep = "parallel_prep"
}

public enum SteerSource: String, Codable, Sendable {
    case voicePartial = "voice_partial"
    case voiceFinal = "voice_final"
    case textPartial = "text_partial"
    case textFinal = "text_final"
    case domChange = "dom_change"
    case systemRecovery = "system_recovery"
}

public struct SteerEvent: Codable, Equatable, Sendable {
    public var source: SteerSource
    public var session: UInt64?
    /// A mic session can contain several independent utterances.
    public var utterance: UInt64?
    /// Monotonic revision counter within an utterance (replaces only `provisionalTail`).
    public var revision: UInt64
    /// Full cumulative user utterance (for voice/text) or concise DOM diff summary.
    public var text: String
    /// Earlier finalized/committed clause prefix preserved intact across revisions.
    public var stablePrefix: String
    /// Active provisional tail that ASR revisions may update without duplicating clauses.
    public var provisionalTail: String
    /// Original unnormalized ASR transcript before optional contextual speech correction.
    public var rawTranscript: String?
    /// Incremental words newly added since last steer (if any).
    public var delta: String?
    public var wordCount: Int
    public var isFinal: Bool
    public var signal: SteerSignal
    public var speechOnsetMs: UInt64?
    public var timestamp: Date

    public init(
        source: SteerSource, session: UInt64? = nil, utterance: UInt64? = nil, revision: UInt64 = 0, text: String,
        stablePrefix: String = "", provisionalTail: String = "", rawTranscript: String? = nil, delta: String? = nil,
        wordCount: Int, isFinal: Bool = false, signal: SteerSignal = .speech, speechOnsetMs: UInt64? = nil,
        timestamp: Date = Date()
    ) {
        self.source = source
        self.session = session
        self.utterance = utterance
        self.revision = revision
        self.text = text
        self.stablePrefix = stablePrefix
        self.provisionalTail = provisionalTail
        self.rawTranscript = rawTranscript
        self.delta = delta
        self.wordCount = wordCount
        self.isFinal = isFinal
        self.signal = signal
        self.speechOnsetMs = speechOnsetMs
        self.timestamp = timestamp
    }

    enum CodingKeys: String, CodingKey {
        case source, session, utterance, revision, text
        case stablePrefix = "stable_prefix"
        case provisionalTail = "provisional_tail"
        case rawTranscript = "raw_transcript"
        case delta
        case wordCount = "word_count"
        case isFinal = "is_final"
        case signal
        case speechOnsetMs = "speech_onset_ms"
        case timestamp
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(SteerSource.self, forKey: .source)
        session = try c.decodeIfPresent(UInt64.self, forKey: .session)
        utterance = try c.decodeIfPresent(UInt64.self, forKey: .utterance)
        revision = try c.decode(.revision, default: 0)
        text = try c.decode(String.self, forKey: .text)
        stablePrefix = try c.decode(.stablePrefix, default: "")
        provisionalTail = try c.decode(.provisionalTail, default: "")
        rawTranscript = try c.decodeIfPresent(String.self, forKey: .rawTranscript)
        delta = try c.decodeIfPresent(String.self, forKey: .delta)
        wordCount = try c.decodeCount(.wordCount)
        isFinal = try c.decode(Bool.self, forKey: .isFinal)
        signal = try c.decode(.signal, default: .speech)
        speechOnsetMs = try c.decodeIfPresent(UInt64.self, forKey: .speechOnsetMs)
        timestamp = try c.decodeTimestamp(.timestamp)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(source, forKey: .source)
        try c.encode(session, forKey: .session)
        try c.encode(utterance, forKey: .utterance)
        try c.encode(revision, forKey: .revision)
        try c.encode(text, forKey: .text)
        if !stablePrefix.isEmpty { try c.encode(stablePrefix, forKey: .stablePrefix) }
        if !provisionalTail.isEmpty { try c.encode(provisionalTail, forKey: .provisionalTail) }
        try c.encodeIfPresent(rawTranscript, forKey: .rawTranscript)
        try c.encode(delta, forKey: .delta)
        try c.encode(wordCount, forKey: .wordCount)
        try c.encode(isFinal, forKey: .isFinal)
        try c.encode(signal, forKey: .signal)
        try c.encodeIfPresent(speechOnsetMs, forKey: .speechOnsetMs)
        try c.encode(Timestamp.string(timestamp), forKey: .timestamp)
    }
}

extension SteerEvent {
    public static func voicePartial(_ full: String, delta: String, words: Int) -> SteerEvent {
        SteerEvent(source: .voicePartial, revision: 1, text: full, provisionalTail: full, delta: delta, wordCount: words)
    }

    public static func voiceFinal(_ full: String, words: Int) -> SteerEvent {
        SteerEvent(source: .voiceFinal, revision: 1, text: full, stablePrefix: full, wordCount: words, isFinal: true)
    }

    public static func textPartial(_ full: String, delta: String, words: Int) -> SteerEvent {
        SteerEvent(source: .textPartial, revision: 1, text: full, provisionalTail: full, delta: delta, wordCount: words)
    }

    public static func textFinal(_ full: String, words: Int) -> SteerEvent {
        SteerEvent(source: .textFinal, revision: 1, text: full, stablePrefix: full, wordCount: words, isFinal: true)
    }

    public static func domChange(_ diff: String) -> SteerEvent {
        SteerEvent(source: .domChange, text: diff, wordCount: diff.splitWhitespace().count)
    }

    public static func prepareSession(_ raw: String) -> SteerEvent {
        SteerEvent(
            source: .systemRecovery, text: raw, provisionalTail: raw, rawTranscript: raw,
            wordCount: raw.splitWhitespace().count, signal: .prepareSession)
    }

    private func with(_ change: (inout SteerEvent) -> Void) -> SteerEvent {
        var copy = self
        change(&copy)
        return copy
    }

    public func withRevision(_ revision: UInt64) -> SteerEvent { with { $0.revision = revision } }

    public func withPrefixTail(_ stablePrefix: String, _ provisionalTail: String) -> SteerEvent {
        with {
            $0.stablePrefix = stablePrefix
            $0.provisionalTail = provisionalTail
        }
    }

    public func withRawTranscript(_ raw: String) -> SteerEvent { with { $0.rawTranscript = raw } }
    public func withSignal(_ signal: SteerSignal) -> SteerEvent { with { $0.signal = signal } }
    public func withSpeechOnsetMs(_ onset: UInt64) -> SteerEvent { with { $0.speechOnsetMs = onset } }

    /// Also makes the session the utterance. Call `inUtterance` afterwards to set another one.
    public func inSession(_ session: UInt64) -> SteerEvent {
        with {
            $0.session = session
            $0.utterance = session
        }
    }

    public func inUtterance(_ id: UInt64) -> SteerEvent { with { $0.utterance = id } }

    /// Replaces only the provisional tail on an ASR correction while preserving any finalized prefix.
    public mutating func applyProvisionalRevision(_ nextTail: String, revision: UInt64, isFinal: Bool) {
        let tail = nextTail.trimmed()
        let prefix = stablePrefix.trimmed()
        self.revision = max(revision, self.revision == .max ? .max : self.revision + 1)
        self.isFinal = isFinal
        text = prefix.isEmpty ? tail : tail.isEmpty ? prefix : "\(prefix) \(tail)"
        if isFinal {
            stablePrefix = text
            provisionalTail = ""
        } else {
            provisionalTail = tail
        }
        wordCount = text.splitWhitespace().count
        timestamp = Date()
    }

    public var priority: ControlPriority {
        if signal == .stop { return .emergencyStop }
        if signal == .hold { return .correctionOrHold }
        return source == .domChange ? .uiaUpdate : .correctionOrHold
    }

    /// Whether this is the same utterance as `earlier` with more words at the end.
    public func extends(_ earlier: SteerEvent) -> Bool {
        !earlier.isFinal && utterance != nil && utterance == earlier.utterance && session == earlier.session
            && wordCount > earlier.wordCount
            && zip(earlier.text.splitWhitespace(), text.splitWhitespace())
                .allSatisfy { $0.equalsIgnoringASCIICase($1) }
    }

    public var isUserIntent: Bool { source != .domChange && source != .systemRecovery }
}

/// What the microphone hears right now. It is state, not an event: the words themselves arrive as events.
public struct SpeechState: Equatable, Sendable {
    public enum Ending: Equatable, Sendable {
        /// The words sent for the utterance are complete. The last of them may have been sent as a partial.
        case finished
        /// Noise, a filler, Eva's own voice or another speaker. Words already sent for it do not count.
        case dismissed
        /// Listening ended before the sentence did.
        case cutOff
    }

    /// The utterance being spoken, from its first sound on.
    public internal(set) var speaking: UInt64?
    /// When that utterance began.
    public internal(set) var began = Date.distantPast
    /// When the user last said a new word or began to speak.
    public internal(set) var lastSign = ContinuousClock.now
    var onsets: [(utterance: UInt64, at: Date)] = []
    var endings: [(utterance: UInt64, how: Ending)] = []

    /// How the utterance ended, `nil` while it goes on or when it is long over.
    public func ending(of utterance: UInt64?) -> Ending? {
        utterance == speaking ? nil : endings.last { $0.utterance == utterance }?.how
    }

    /// When the utterance began, for the latest few.
    public func onset(of utterance: UInt64?) -> Date? { onsets.last { $0.utterance == utterance }?.at }

    /// Whether to wait for what the user is about to say. Without a new word this ends after `limit`, so a stuck
    /// microphone cannot hold up a task.
    public func holdsActions(limit: Duration) -> Bool { speaking != nil && ContinuousClock.now - lastSign < limit }

    public static func == (a: Self, b: Self) -> Bool {
        a.speaking == b.speaking && a.began == b.began && a.lastSign == b.lastSign
            && a.onsets.elementsEqual(b.onsets) { $0 == $1 } && a.endings.elementsEqual(b.endings) { $0 == $1 }
    }
}

/// Coordinates real-time mid-flight steers and instant emergency abort across UI, voice, accessibility and agent.
/// Share one instance.
public final class SteeringHub: @unchecked Sendable {
    private let tx = BroadcastSender<SteerEvent>(capacity: 256)
    private let cancelFlag = AtomicFlag()
    private let pausedFlag = AtomicFlag()
    private let taskFlag = AtomicFlag()
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var nextWaiter: UInt64 = 0
    private var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    /// Guards the order of what the user says. Never taken together with `lock`.
    private let intentLock = NSLock()
    private var intents: UInt64 = 0
    private var heard = SpeechState()
    private let speechTx = BroadcastSender<Void>(capacity: 4)

    public init() {}

    public func subscribe() -> BroadcastReceiver<SteerEvent> { tx.subscribe() }

    /// The order of the calls is the order in which every receiver sees the events.
    public func send(_ event: SteerEvent) {
        intentLock.withLock {
            if event.isUserIntent {
                intents += 1
                heard.lastSign = .now
            }
            tx.send(event)
        }
    }

    // MARK: Intent and speech

    /// Goes up by one with everything the user says or types, at the same instant as receivers get the event.
    /// An action planned at an older revision must not start.
    public var intentRevision: UInt64 { intentLock.withLock { intents } }

    public var speech: SpeechState { intentLock.withLock { heard } }

    /// Both at the same instant.
    public var intentAndSpeech: (revision: UInt64, speech: SpeechState) { intentLock.withLock { (intents, heard) } }

    /// The user made a first sound. Nothing is recognised yet.
    public func speechBegan(_ utterance: UInt64, at date: Date = Date()) {
        intentLock.withLock {
            heard.speaking = utterance
            heard.began = date
            heard.lastSign = .now
            heard.onsets = heard.onsets.suffix(7) + [(utterance, date)]
        }
        speechTx.send(())
    }

    /// Send the last words of the utterance first.
    public func speechEnded(_ utterance: UInt64, _ how: SpeechState.Ending) {
        intentLock.withLock {
            if heard.speaking == utterance { heard.speaking = nil }
            heard.endings = heard.endings.suffix(7) + [(utterance, how)]
        }
        speechTx.send(())
    }

    /// Gets a message whenever speech begins or ends.
    public func subscribeToSpeech() -> BroadcastReceiver<Void> { speechTx.subscribe() }

    // MARK: Stop

    public func resetForRun() {
        cancelFlag.store(false)
        pausedFlag.store(false)
    }

    /// Whether a task is running that "no" or "wait" can refer to. The agent sets it.
    public var hasActiveTask: Bool {
        get { taskFlag.load() }
        set { taskFlag.store(newValue) }
    }

    public var cancelEpoch: UInt64 { lock.withLock { epoch } }

    public func requestCancel() {
        // ALWAYS wake all async waiters and broadcast receivers — even on repeated Stop clicks!
        let waiting = lock.withLock {
            epoch &+= 1
            cancelFlag.store(true)
            defer { waiters.removeAll() }
            return waiters.values.map { $0 }
        }
        for w in waiting { w.resume() }
        var wake = SteerEvent.domChange("")
        wake.source = .systemRecovery
        wake.signal = .stop
        send(wake)
    }

    /// Returns immediately if already cancelled, or the instant `requestCancel()` is called.
    /// It also returns when the calling task is cancelled, so it can lose a race in a task group.
    public func cancelled() async {
        while !isCancelled && !Task.isCancelled {
            let id = lock.withLock { () -> UInt64 in
                nextWaiter += 1
                return nextWaiter
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let wait = lock.withLock { () -> Bool in
                        // Checked under the lock, so a cancel in between cannot be missed.
                        if cancelFlag.load() || Task.isCancelled { return false }
                        waiters[id] = continuation
                        return true
                    }
                    if !wait { continuation.resume() }
                }
            } onCancel: {
                lock.withLock { waiters.removeValue(forKey: id) }?.resume()
            }
        }
    }

    public var isCancelled: Bool { cancelFlag.load() }

    public func setPaused(_ paused: Bool) { pausedFlag.store(paused) }

    public var isPaused: Bool { pausedFlag.load() }

    /// The live cancel flag, for code that polls it.
    public func cancelHandle() -> AtomicFlag { cancelFlag }
}
