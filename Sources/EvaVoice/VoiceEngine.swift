import EvaCore
import Foundation

public struct VoiceUiState: Equatable, Sendable {
    public var ready = false
    public var listening = false
    /// True when the local speech engine was automatically released after inactivity to free RAM.
    /// Pressing the mic shortcut reloads it seamlessly on demand.
    public var unloadedIdle = false
    /// True while an unloaded speech engine is loading again.
    public var reloading = false
    public var micName = ""
    public var backendLabel = ""
    public var partialTranscript = ""
    public var lastHeard = ""
    public var rmsLevel: Float = 0
    /// Always 16 levels, newest last.
    public var waveform = [Float](repeating: 0, count: 16)
    public var lastError: String?

    public init() {}
}

/// The replaceable parts of the voice engine.
public struct VoiceDependencies: Sendable {
    /// Runs on the voice worker thread and may block.
    public var makeTranscriber: @Sendable (VoiceConfig) throws -> any Transcriber
    public var makeVad: @Sendable (_ silenceMs: UInt64, _ frameMs: UInt64) -> any VoiceActivityDetector
    public var makeInput: @Sendable () -> any AudioInput
    public var speakerProfilePath: URL

    public init(
        makeTranscriber: @escaping @Sendable (VoiceConfig) throws -> any Transcriber = { _ in
            try SpeechFrameworkTranscriber()
        },
        makeVad: @escaping @Sendable (UInt64, UInt64) -> any VoiceActivityDetector = {
            SimpleVad(silenceMs: $0, frameMs: $1)
        },
        makeInput: @escaping @Sendable () -> any AudioInput = { MicrophoneInput() },
        speakerProfilePath: URL = SpeakerProfile.defaultPath()
    ) {
        self.makeTranscriber = makeTranscriber
        self.makeVad = makeVad
        self.makeInput = makeInput
        self.speakerProfilePath = speakerProfilePath
    }

    public static var system: VoiceDependencies { VoiceDependencies() }
}

/// A blocking queue between threads (`std::sync::mpsc`).
final class BlockingQueue<Element>: @unchecked Sendable {
    enum Received {
        case value(Element)
        case timeout
        case closed
    }

    private let condition = NSCondition()
    private var items: [Element] = []
    private var closed = false
    private let capacity: Int

    init(capacity: Int = .max) { self.capacity = capacity }

    /// Drops the item when full or closed.
    func send(_ item: Element) {
        condition.withLock {
            guard !closed, items.count < capacity else { return }
            items.append(item)
            condition.signal()
        }
    }

    func close() {
        condition.withLock {
            closed = true
            condition.broadcast()
        }
    }

    func tryReceive() -> Element? {
        condition.withLock { items.isEmpty ? nil : items.removeFirst() }
    }

    /// Waits for at most `timeout` seconds, or forever when `nil`.
    func receive(timeout: TimeInterval?) -> Received {
        let deadline = timeout.map { Date(timeIntervalSinceNow: $0) } ?? .distantFuture
        condition.lock()
        defer { condition.unlock() }
        while items.isEmpty {
            if closed { return .closed }
            if !condition.wait(until: deadline) && items.isEmpty { return .timeout }
        }
        return .value(items.removeFirst())
    }
}

enum VoiceCommand {
    case reload(VoiceConfig)
    case startListening
    case stopListening
    case setDevice(String?)
    case shutdown
}

/// Manages always-listening local microphone capture, 16 kHz resampling, on-device speech to text,
/// pre-speech buffered VAD, and live ~3-word mid-flight steering into `SteeringHub`.
///
public final class VoiceEngine: @unchecked Sendable {
    private let commands: BlockingQueue<VoiceCommand>
    private let shared: VoiceShared

    public static func start(
        _ config: VoiceConfig, hub: SteeringHub, dependencies: VoiceDependencies = .system
    ) -> VoiceEngine {
        VoiceEngine(config, hub, dependencies)
    }

    private init(_ config: VoiceConfig, _ hub: SteeringHub, _ dependencies: VoiceDependencies) {
        var initial = VoiceUiState()
        initial.backendLabel = "Initializing local STT..."
        let shared = VoiceShared(feedbackMode: config.feedbackMode, state: initial)
        let commands = BlockingQueue<VoiceCommand>()
        self.shared = shared
        self.commands = commands
        // The worker must not retain `self`, or the engine could never be released.
        let thread = Thread {
            let worker = VoiceWorker(hub: hub, commands: commands, shared: shared, dependencies: dependencies)
            var next: VoiceConfig? = config
            while let current = next {
                next = worker.run(current)
            }
        }
        thread.name = "eva-voice-worker"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    deinit {
        shared.listening.store(false)
        commands.send(.shutdown)
    }

    /// Routes live transcripts into the human confirmation popup without sending
    /// `"yes"` / `"no"` as a new agent task into `SteeringHub`.
    public func setConfirmIntercept(_ active: Bool) {
        shared.confirmTranscript = ""
        shared.confirmIntercept.store(active)
    }

    public var confirmTranscript: String { shared.confirmTranscript }
    public var corrector: ContextSpeechCorrector { shared.corrector }
    public var speechGuard: SpeechFeedbackGuard { shared.speechGuard }

    public func reload(_ config: VoiceConfig) {
        commands.send(.reload(config))
    }

    public func startListening() {
        shared.listening.store(true)
        commands.send(.startListening)
    }

    public func stopListening() {
        shared.listening.store(false)
        commands.send(.stopListening)
    }

    /// Preserve the current listening state when selecting an input device.
    public func setInputDevice(_ deviceName: String?) {
        commands.send(.setDevice(deviceName))
    }

    /// Returns whether the engine is now listening.
    @discardableResult
    public func toggleListening() -> Bool {
        if isListening {
            stopListening()
            return false
        }
        startListening()
        return true
    }

    public var isListening: Bool { shared.listening.load() }

    public var uiState: VoiceUiState { shared.ui }

    public func shutdown() {
        shared.listening.store(false)
        commands.send(.shutdown)
    }
}

private enum ListenExit {
    case reload(VoiceConfig)
    case muted
    case switchDevice
    case shutdown
}

private final class VoiceWorker {
    let hub: SteeringHub
    let commands: BlockingQueue<VoiceCommand>
    let shared: VoiceShared
    let dependencies: VoiceDependencies

    init(
        hub: SteeringHub, commands: BlockingQueue<VoiceCommand>, shared: VoiceShared,
        dependencies: VoiceDependencies
    ) {
        self.hub = hub
        self.commands = commands
        self.shared = shared
        self.dependencies = dependencies
    }

    private func silenceMeters() {
        shared.updateUi {
            $0.listening = false
            $0.rmsLevel = 0
            $0.waveform = [Float](repeating: 0, count: 16)
        }
    }

    /// Runs until shutdown (`nil`) or until a reload supplies the next configuration.
    func run(_ config: VoiceConfig) -> VoiceConfig? {
        let listening = shared.listening
        shared.speechGuard.setMode(config.feedbackMode)
        let verifier = SpeakerVerifier(
            enabled: config.speakerFilterEnabled, threshold: config.speakerThreshold,
            profile: SpeakerProfile.load(from: dependencies.speakerProfilePath))
        var engine: (any Transcriber)?
        var activeBackendLabel = ""
        var unloadedForIdle = false
        if config.enabled {
            do {
                let loaded = try dependencies.makeTranscriber(config)
                voiceLog.info("Local STT ready: \(loaded.label)")
                activeBackendLabel = loaded.label
                engine = loaded
                shared.updateUi {
                    $0.ready = true
                    $0.unloadedIdle = false
                    $0.reloading = false
                    $0.backendLabel = loaded.label
                    $0.lastError = nil
                }
            } catch {
                voiceLog.warning("Local STT unavailable (text steering still active): \(error.localizedDescription)")
                shared.updateUi {
                    $0.ready = false
                    $0.unloadedIdle = false
                    $0.reloading = false
                    $0.backendLabel = "Text mode (local speech model unavailable)"
                    $0.lastError = error.localizedDescription
                }
            }
        } else {
            shared.updateUi {
                $0.unloadedIdle = false
                $0.reloading = false
                $0.backendLabel = "Voice disabled in settings"
            }
        }

        let silenceMs = min(max(config.vadSilenceMs, 380), 1100)
        var vad: (any VoiceActivityDetector)?
        var selectedDevice = config.inputDevice
        var idleSince = Date()

        // Auto-start true always-listening mode as soon as local STT is ready!
        if engine != nil && config.alwaysListening { listening.store(true) }

        while true {
            if listening.load() {
                // If the engine was released during idle standby, load it again on demand!
                if engine == nil && unloadedForIdle && config.enabled {
                    shared.updateUi {
                        $0.reloading = true
                        $0.backendLabel = "Loading speech model…"
                        $0.lastError = nil
                    }
                    do {
                        let loaded = try dependencies.makeTranscriber(config)
                        voiceLog.info("Reloaded local STT on shortcut wake: \(loaded.label)")
                        activeBackendLabel = loaded.label
                        engine = loaded
                        unloadedForIdle = false
                        shared.updateUi {
                            $0.ready = true
                            $0.unloadedIdle = false
                            $0.reloading = false
                            $0.backendLabel = loaded.label
                        }
                    } catch {
                        voiceLog.error("Failed to reload STT on wake: \(error.localizedDescription)")
                        listening.store(false)
                        shared.updateUi {
                            $0.ready = false
                            $0.reloading = false
                            $0.unloadedIdle = false
                            $0.lastError = "Speech reload failed: \(error.localizedDescription)"
                        }
                        continue
                    }
                }

                guard let transcriber = engine else {
                    listening.store(false)
                    continue
                }
                let detector = vad ?? dependencies.makeVad(silenceMs, 32)
                vad = detector
                detector.reset()
                shared.updateUi {
                    $0.listening = true
                    $0.partialTranscript = ""
                    $0.lastError = nil
                }

                let result = Result {
                    try listen(transcriber, detector, config, verifier, &selectedDevice)
                }

                transcriber.reset()
                idleSince = Date()
                switch result {
                case .success(.reload(let next)):
                    return next
                case .success(.shutdown):
                    silenceMeters()
                    return nil
                case .success(.switchDevice):
                    // Immediately re-enter the loop with the newly selected microphone!
                    continue
                case .success(.muted):
                    silenceMeters()
                case .failure(let error):
                    voiceLog.error("Always-listening mic stream error: \(error.localizedDescription)")
                    silenceMeters()
                    shared.updateUi { $0.lastError = "Mic error: \(error.localizedDescription)" }
                    // If user did not mute, retry cleanly after a short backoff (e.g. USB mic reconnect)
                    if listening.load() { Thread.sleep(forTimeInterval: 2) }
                }
                continue
            }

            // Idle / muted: block on commands with 0% CPU usage; if `idleUnloadSecs > 0` and
            // the engine is still loaded, wake once when the timeout expires to release it!
            var timeout: TimeInterval?
            if config.idleUnloadSecs > 0 && engine != nil {
                timeout = max(Double(config.idleUnloadSecs) - Date().timeIntervalSince(idleSince), 0)
            }
            let received: BlockingQueue<VoiceCommand>.Received =
                timeout == 0 ? .timeout : commands.receive(timeout: timeout)

            switch received {
            case .value(.reload(let next)):
                return next
            case .value(.shutdown), .closed:
                return nil
            case .timeout:
                if engine != nil {
                    engine = nil
                    vad = nil
                    unloadedForIdle = true
                    voiceLog.info("Unloaded local STT after \(config.idleUnloadSecs)s of inactivity (will reload on shortcut)")
                    let label = activeBackendLabel.isEmpty
                        ? "Standby (model unloaded to save RAM)" : "\(activeBackendLabel) · Standby (unloaded)"
                    shared.updateUi {
                        $0.ready = true
                        $0.unloadedIdle = true
                        $0.reloading = false
                        $0.backendLabel = label
                    }
                }
            case .value(.startListening):
                listening.store(engine != nil || (unloadedForIdle && config.enabled))
            case .value(.setDevice(let device)):
                selectedDevice = device
            case .value(.stopListening):
                idleSince = Date()
                listening.store(false)
                silenceMeters()
            }
        }
    }

    /// Runs one mic session until muted, device-switched, reloaded or shut down.
    private func listen(
        _ transcriber: any Transcriber, _ vad: any VoiceActivityDetector, _ config: VoiceConfig,
        _ verifier: SpeakerVerifier, _ selectedDevice: inout String?
    ) throws -> ListenExit {
        let audio = BlockingQueue<[Float]>(capacity: 128)
        let input = dependencies.makeInput()
        let info = try input.start(
            preferredDevice: selectedDevice, onChunk: { audio.send($0) }, onStop: { audio.close() })
        defer { input.stop() }
        voiceLog.info("Always-listening mic started: \(info.deviceName) (\(info.sampleRate)Hz, \(info.channels)ch)")
        shared.updateUi { $0.micName = info.deviceName }

        let session = ListeningSession(
            transcriber: transcriber, vad: vad, hub: hub, shared: shared, stride: config.steerWordStride,
            contextualCorrection: config.contextualCorrection, verifier: verifier)
        var exit = ListenExit.muted

        while shared.listening.load() {
            var switchNow = false
            while let command = commands.tryReceive() {
                switch command {
                case .reload(let next):
                    return .reload(next)
                case .shutdown:
                    exit = .shutdown
                    shared.listening.store(false)
                case .stopListening:
                    exit = .muted
                    shared.listening.store(false)
                case .setDevice(let device):
                    selectedDevice = device
                    exit = .switchDevice
                    switchNow = true
                case .startListening:
                    break
                }
            }
            if switchNow || !shared.listening.load() { break }

            switch audio.receive(timeout: 0.035) {
            case .value(let chunk): try session.process(chunk)
            case .timeout: continue
            case .closed: return exit
            }
        }
        return exit
    }
}

/// Live diagnostic probe for `eva test-mic`: opens the default input, records `durationMs`,
/// resamples to 16 kHz, and reports device info, sample count, ambient/peak RMS and VAD results.
/// Blocks, and needs microphone permission.
public func probeMicrophone(
    durationMs: UInt64, dependencies: VoiceDependencies = .system
) throws -> String {
    let audio = BlockingQueue<[Float]>(capacity: 256)
    let input = dependencies.makeInput()
    let info = try input.start(
        preferredDevice: nil, onChunk: { audio.send($0) }, onStop: { audio.close() })
    defer { input.stop() }

    let vad = dependencies.makeVad(512, 32)
    var acc: [Float] = []
    var totalSamples = 0
    var peakRms: Float = 0
    var minRms = Float.greatestFiniteMagnitude
    var peakProbability: Float = 0
    var voicedFrames = 0
    var totalFrames = 0
    let deadline = Date(timeIntervalSinceNow: Double(max(durationMs, 300)) / 1000)

    while Date() < deadline {
        switch audio.receive(timeout: 0.04) {
        case .value(let chunk):
            totalSamples += chunk.count
            acc += chunk
            while acc.count >= 512 {
                let result = vad.process(Array(acc.prefix(512)))
                acc.removeFirst(512)
                peakRms = max(peakRms, result.rms)
                minRms = min(minRms, result.rms)
                peakProbability = max(peakProbability, result.probability)
                if result.voiced { voicedFrames += 1 }
                totalFrames += 1
            }
        case .timeout:
            continue
        case .closed:
            throw EvaError("the microphone stopped during the probe")
        }
    }

    return String(
        format: "Device: %@ | Native: %dHz %dch F32 | VAD: %@ | 16kHz samples: %d (%d frames) | "
            + "min_rms=%.5f peak_rms=%.5f | peak_speech_prob=%.3f | voiced_frames=%d/%d",
        info.deviceName, info.sampleRate, info.channels, vad.label, totalSamples, totalFrames,
        totalFrames == 0 ? 0 : minRms, peakRms, peakProbability, voicedFrames, totalFrames)
}
