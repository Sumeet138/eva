import EvaCore
import Foundation
import os

let voiceLog = Logger(subsystem: "eva", category: "voice")

/// State shared between `VoiceEngine` and its worker thread.
final class VoiceShared: @unchecked Sendable {
    private let lock = NSLock()
    private var state: VoiceUiState
    private var confirmText = ""
    let listening = AtomicFlag()
    let confirmIntercept = AtomicFlag()
    let corrector = ContextSpeechCorrector()
    let speechGuard: SpeechFeedbackGuard

    init(feedbackMode: VoiceFeedbackMode, state: VoiceUiState = VoiceUiState()) {
        speechGuard = SpeechFeedbackGuard(mode: feedbackMode)
        self.state = state
    }

    var ui: VoiceUiState { lock.withLock { state } }

    func updateUi(_ change: (inout VoiceUiState) -> Void) {
        lock.withLock { change(&state) }
    }

    var confirmTranscript: String {
        get { lock.withLock { confirmText } }
        set { lock.withLock { confirmText = newValue } }
    }
}

/// One continuous always-listening mic session across unlimited utterances. It knows nothing about
/// audio devices or speech engines: feed it 16 kHz audio and it sends steering events to the hub.
final class ListeningSession {
    static let frameSize = 512

    private let transcriber: any Transcriber
    private let vad: any VoiceActivityDetector
    private let hub: SteeringHub
    private let shared: VoiceShared
    private let contextualCorrection: Bool
    private let verifier: SpeakerVerifier
    private let clockMs: () -> UInt64

    private var steerer: IncrementalWordSteerer
    private var acc: [Float] = []
    // Ephemeral timestamped ring buffer (~1.5s) replays only unconsumed frames across barge-in boundaries
    private var ring = AudioRingBuffer(capacityFrames: 48)
    private var utterancePcm: [Float] = []
    private let session: UInt64
    private var utterance: UInt64
    private var utteranceOnsetMs: UInt64?
    private var sentPartial = ""
    private var speechEpoch: UInt64
    private var streamActive = false
    private var lastPartial = ""
    private var speechFrames = 0
    private var quietFrames = 0
    private let silenceLimit: Int
    /// The end of the words is the end of the utterance, also when a fan or music keeps the level up.
    private var stability = TranscriptStability()
    private var onset = Date()
    private var hasAnnounced = false
    /// The last utterance ended while the sound went on. Until it is quiet again, sound alone does not pause Eva.
    private var isRoomNoisy = false

    init(
        transcriber: any Transcriber, vad: any VoiceActivityDetector, hub: SteeringHub, shared: VoiceShared,
        stride: Int, contextualCorrection: Bool, verifier: SpeakerVerifier, clockMs: (() -> UInt64)? = nil
    ) {
        self.transcriber = transcriber
        self.vad = vad
        self.hub = hub
        self.shared = shared
        self.contextualCorrection = contextualCorrection
        self.verifier = verifier
        if let clockMs {
            self.clockMs = clockMs
        } else {
            let start = DispatchTime.now().uptimeNanoseconds
            self.clockMs = { (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        }
        steerer = IncrementalWordSteerer(stride: stride)
        session = nextSession()
        utterance = session
        speechEpoch = hub.cancelEpoch
        silenceLimit = vad.silenceLimitFrames
    }

    deinit {
        // Muted or switched to another microphone in the middle of a sentence.
        if streamActive { hub.speechEnded(utterance, .cutOff) }
    }

    /// Takes audio in chunks of any size. Throws when the transcriber cannot start an utterance.
    func process(_ chunk: [Float]) throws {
        acc += chunk
        while acc.count >= Self.frameSize {
            let frame = Array(acc.prefix(Self.frameSize))
            acc.removeFirst(Self.frameSize)
            try processFrame(frame)
        }
    }

    private func corrected(_ text: String) -> CorrectionOutcome {
        contextualCorrection
            ? shared.corrector.correct(text) : CorrectionOutcome(rawTranscript: text, corrected: text)
    }

    private func processFrame(_ frame: [Float]) throws {
        let verdict = vad.process(frame)
        let (voiced, rms) = (verdict.voiced, verdict.rms)
        let nowMs = clockMs()
        let frameSeq = ring.push(timestampMs: nowMs, rms: rms, voiced: voiced, samples: frame)

        shared.updateUi {
            $0.rmsLevel = rms
            $0.waveform.removeFirst()
            $0.waveform.append(min(max(rms * 32, 0.06), 1))
        }

        if !streamActive {
            guard voiced else {
                isRoomNoisy = false
                return
            }
            // Cancel any active spoken feedback immediately on user barge-in!
            shared.speechGuard.cancelOnBargeIn()
            try transcriber.beginStream()
            streamActive = true
            utterance = nextSession()
            utteranceOnsetMs = nowMs
            // Eva pauses at the first sound, long before there are words. An answer to the confirmation card is no
            // instruction, so it pauses nothing.
            onset = Date()
            hasAnnounced = false
            stability = TranscriptStability()
            if !isRoomNoisy { announce() }
            utterancePcm.removeAll()
            sentPartial = ""
            speechEpoch = hub.cancelEpoch
            steerer.reset()
            lastPartial = ""
            speechFrames = 0
            quietFrames = 0

            // Replay ONLY unconsumed ring frames (up to 14 frames / ~448ms) so opening
            // interruption syllables ("no, Ahmed") are never clipped or double-fed!
            let lead = ring.takeUnconsumedPcm(maxFrames: 14)
            if !lead.isEmpty {
                if utterancePcm.count < 48_000 { utterancePcm += lead }
                _ = try? transcriber.feed(lead, voiced: true)
                // Current frame was included in `lead`, skip feeding it twice!
                speechFrames += 1
                return
            }
        }

        speechFrames += 1
        quietFrames = voiced ? 0 : quietFrames + 1
        ring.markConsumed(frameSeq)
        if voiced && utterancePcm.count < 48_000 { utterancePcm += frame }

        // Feed clean un-distorted 16kHz PCM directly to STT, without pumping AGC.
        var hasNewWords = false
        if let text = try? transcriber.feed(frame, voiced: voiced) {
            let trimmed = text.trimmed()
            if !trimmed.isEmpty && trimmed != lastPartial {
                lastPartial = trimmed
                hasNewWords = true
                announce()
                handlePartial()
            }
        }
        stability.observe(rms, hasNewWords: hasNewWords)

        // Wall-clock gaps between recognizer updates are not pauses. On a
        // loaded CPU, several voiced frames can share the same transcript.
        // `stability` therefore counts audio and waits much longer than such a gap.
        if verdict.utteranceEnded || quietFrames >= silenceLimit || speechFrames >= 900 {
            finishUtterance()
        } else if stability.isOver(silenceLimit: silenceLimit) {
            voiceLog.info("No new words while the sound goes on: ending the utterance")
            vad.learnNoise(stability.level)
            isRoomNoisy = voiced
            finishUtterance()
        }
    }

    /// Tells the hub once per utterance that the user speaks.
    private func announce() {
        if hasAnnounced || shared.confirmIntercept.load() { return }
        hasAnnounced = true
        hub.speechBegan(utterance, at: onset)
    }

    private func handlePartial() {
        let partial = lastPartial
        shared.updateUi { $0.partialTranscript = partial }

        // While the confirmation card is waiting for a spoken Yes/No, route speech
        // exclusively to the confirm prompt without launching a separate agent task.
        if shared.confirmIntercept.load() {
            shared.confirmTranscript = partial
            endPause()
        } else if isCancelCommand(partial) {
            voiceLog.info("Voice cancel keyword detected: \(partial)")
            hub.requestCancel()
        } else if shared.speechGuard.isLikelySelfEcho(partial, isStopCommand: false) {
            // Ignore our own spoken playback echo
            endPause()
        } else if speechEpoch != hub.cancelEpoch {
            // Discard the rest of an utterance interrupted by Stop.
        } else {
            steer(corrected(partial))
        }
    }

    private func steer(_ outcome: CorrectionOutcome) {
        while true {
            let (decision, signal) = steerer.onPartialAdaptive(outcome.corrected, requireWordBoundary: false)
            switch decision {
            case .stop:
                hub.requestCancel()
                return
            case .hold(let raw):
                hub.setPaused(true)
                send(SteerEvent.voicePartial(raw, delta: raw, words: 1)
                    .inSession(session)
                    .inUtterance(utterance)
                    .withRevision(steerer.revision)
                    .withSignal(.hold)
                    .withRawTranscript(outcome.rawTranscript))
                return
            case .prepareSession(let raw):
                send(SteerEvent.prepareSession(raw).inSession(session).inUtterance(utterance))
                return
            case .emitPartial(let full, let delta, let wordCount, _):
                voiceLog.info("Voice steer (\(wordCount) words, \(signal.rawValue)): full=\(full) delta=\(delta)")
                sentPartial = full
                send(SteerEvent.voicePartial(full, delta: delta, words: wordCount)
                    .inSession(session)
                    .inUtterance(utterance)
                    .withRevision(steerer.revision)
                    .withSignal(signal)
                    .withRawTranscript(outcome.rawTranscript))
            case .none, .finalize:
                return
            }
        }
    }

    /// What is being said is not meant as an instruction. The utterance itself goes on.
    private func endPause() {
        if hub.speech.speaking == utterance { hub.speechEnded(utterance, .cutOff) }
    }

    private func send(_ event: SteerEvent) {
        hub.send(utteranceOnsetMs.map { event.withSpeechOnsetMs($0) } ?? event)
    }

    private func finishUtterance() {
        let finalText: String
        do {
            finalText = try transcriber.finalize()
        } catch {
            voiceLog.warning("Speech finalize failed: \(error.localizedDescription)")
            shared.updateUi { $0.lastError = "Speech recognition failed: \(error.localizedDescription)" }
            finalText = lastPartial
        }
        let finalTrimmed = finalText.trimmed()
        let chosenRaw = finalTrimmed.isEmpty ? lastPartial.trimmed() : finalTrimmed
        var ending = SpeechState.Ending.dismissed

        if shared.confirmIntercept.load() {
            ending = .cutOff
            if !chosenRaw.isEmpty {
                shared.confirmTranscript = chosenRaw
                shared.updateUi {
                    $0.lastHeard = chosenRaw
                    $0.partialTranscript = ""
                }
            } else {
                shared.updateUi { $0.partialTranscript = "" }
            }
        } else if !chosenRaw.isEmpty
            && (!isFillerNoise(chosenRaw) || (hub.hasActiveTask && isShortReaction(chosenRaw))) {
            let isStop = isCancelCommand(chosenRaw)
            let speaker = verifier.verify(utterancePcm, isStopCommand: isStop)
            let echo = shared.speechGuard.isLikelySelfEcho(chosenRaw, isStopCommand: isStop)
            let outcome = corrected(chosenRaw)
            let chosen = outcome.corrected
            voiceLog.info("Voice utterance finalized: \(chosen) (speaker=\(String(describing: speaker)), echo=\(echo))")
            shared.updateUi {
                $0.lastHeard = chosen
                $0.partialTranscript = ""
            }
            if isStop {
                ending = .cutOff
                hub.requestCancel()
            } else if echo || !speaker.shouldAcceptForCapture {
                voiceLog.debug("Ignored utterance (echo=\(echo) speaker=\(String(describing: speaker)))")
            } else if speechEpoch != hub.cancelEpoch {
                // Stop must also suppress a late confirmation after cancellation.
                ending = .cutOff
            } else if sameTranscript(chosen, sentPartial) {
                // The run has these words already. The ending tells it that no more follow.
                ending = .finished
            } else if case .finalize(let full, _, let wordCount, _) = steerer.onFinal(chosen) {
                ending = .finished
                send(SteerEvent.voiceFinal(full, words: wordCount)
                    .inSession(session)
                    .inUtterance(utterance)
                    .withRevision(steerer.revision + 1)
                    .withSignal(classifySpeechSignal(full))
                    .withRawTranscript(outcome.rawTranscript))
            }
        } else {
            shared.updateUi { $0.partialTranscript = "" }
        }

        // After the last event, so whoever sees the ending can also read all the words.
        hub.speechEnded(utterance, ending)

        // Reset ONLY this utterance and STAY ALWAYS LISTENING!
        transcriber.reset()
        steerer.reset()
        vad.resetUtterance()
        utterancePcm.removeAll()
        utteranceOnsetMs = nil
        lastPartial = ""
        streamActive = false
        speechFrames = 0
        quietFrames = 0
    }
}

/// Finds the end of an utterance from the transcript, for rooms where the level never drops. Counts 32 ms frames.
struct TranscriptStability {
    /// About 0.9 s without a new word when the sound dropped to less than half of what it was during the words.
    static let quieterLimit = 28
    /// About 1.8 s when it is as loud as before: the user may be drawing out a word, or the recognizer is behind.
    static let loudLimit = 56
    /// About 2.6 s of sound that gave no words at all.
    static let wordlessLimit = 80

    private var frames = 0
    private var sum: Float = 0
    /// The loudest stretch between two changes of the transcript, `nil` before the first word.
    private var wordLevel: Float?

    /// The mean level since the last new word.
    var level: Float { frames == 0 ? 0 : sum / Float(frames) }

    mutating func observe(_ rms: Float, hasNewWords: Bool) {
        frames += 1
        sum += rms
        if hasNewWords {
            wordLevel = max(wordLevel ?? 0, level)
            (frames, sum) = (0, 0)
        }
    }

    /// `silenceLimit` is the pause that the user's settings allow inside a sentence.
    func isOver(silenceLimit: Int) -> Bool {
        guard let wordLevel else { return frames >= max(Self.wordlessLimit, silenceLimit) }
        return frames >= max(level < wordLevel / 2 ? Self.quieterLimit : Self.loudLimit, silenceLimit)
    }
}

func isCancelCommand(_ text: String) -> Bool {
    var clean = String(String.UnicodeScalarView(
        text.unicodeScalars.filter { $0.isAlphanumeric || $0.properties.isWhitespace }
    )).trimmed().asciiLowercased()
    clean = Russian.command(clean) ?? clean
    var command = clean[...]
    let prefixes = ["okay ", "ok ", "hey ", "no ", "wait ", "please ", "just "]
    while let rest = prefixes.lazy.compactMap({ command.strippingPrefix($0) }).first {
        command = rest.trimmingScalarsStart { $0.properties.isWhitespace }
    }
    command = command.strippingSuffix(" please") ?? command
    return [
        "stop", "cancel", "abort", "stop now", "cancel that", "stop it", "stop that", "stop this",
        "stop stop", "stop stop stop", "stop drawing", "stop typing", "stop clicking", "cancel it", "cancel this",
    ].contains(String(command))
}

func sameTranscript(_ a: String, _ b: String) -> Bool {
    func normalized(_ s: String) -> String {
        String(s.trimmed().trimmingScalarsEnd { ".?!,".unicodeScalars.contains($0) }).lowercased()
    }
    return normalized(a) == normalized(b)
}

func isFillerNoise(_ text: String) -> Bool {
    !hasActionableText(text)
}

/// "No.", "No, no!", "Wait." or "In there.": nothing to act on by itself, but it corrects or holds a running task.
func isShortReaction(_ text: String) -> Bool {
    let words = (Russian.interpret(text) ?? text).asciiLowercased()
        .unicodeScalars.split { !$0.isAlphanumeric }.map { String($0) }
    return words.count <= 4 && words.contains { ["no", "nope", "nah", "wait", "there"].contains($0) }
}
