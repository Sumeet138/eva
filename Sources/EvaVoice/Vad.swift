/// The verdict for one audio frame.
public struct VadFrame: Equatable, Sendable {
    public var voiced: Bool
    public var rms: Float
    /// Speech probability. Detectors without a model report 1 or 0.
    public var probability: Float
    /// True on the frame where enough silence followed speech.
    public var utteranceEnded: Bool

    public init(voiced: Bool, rms: Float, probability: Float, utteranceEnded: Bool) {
        self.voiced = voiced
        self.rms = rms
        self.probability = probability
        self.utteranceEnded = utteranceEnded
    }
}

/// Frame-based speech detection over 16 kHz mono audio. The engine feeds 512-sample (32 ms) frames.
public protocol VoiceActivityDetector: AnyObject {
    var label: String { get }
    var silenceLimitFrames: Int { get }
    /// Forget everything, including what was learned about the room.
    func reset()
    /// Forget the current utterance only.
    func resetUtterance()
    func process(_ frame: [Float]) -> VadFrame
    /// Sound of this level went on without any words, so it is the room and not the user.
    func learnNoise(_ rms: Float)
}

extension VoiceActivityDetector {
    public func learnNoise(_ rms: Float) {}
}

/// Adaptive, non-poisoning energy detector for always-listening microphones.
///
/// Unlike naive calibrators that lock onto speech if the user talks immediately, this tracks
/// the ambient floor asymmetrically (fast downward tracking, ultra-slow upward tracking only
/// during non-speech), so quiet laptop/USB mics trigger on the very first voiced frame.
public final class SimpleVad: VoiceActivityDetector {
    public private(set) var noiseFloor: Float = 0.0012
    private var speechFrames = 0
    private var silenceFrames = 0
    public private(set) var isInSpeech = false
    public let silenceLimitFrames: Int

    /// `frameMs`: duration of each audio chunk (32ms for 512 samples @ 16kHz)
    public init(silenceMs: UInt64, frameMs: UInt64) {
        silenceLimitFrames = Int(max(silenceMs / max(frameMs, 1), 12))
    }

    public var label: String { "Adaptive RMS VAD" }

    /// Reset per-utterance state while preserving the learned ambient `noiseFloor`.
    public func resetUtterance() {
        speechFrames = 0
        silenceFrames = 0
        isInSpeech = false
    }

    public func reset() {
        noiseFloor = 0.0012
        resetUtterance()
    }

    /// The floor never rises during speech, so a fan that is taken for speech would stay speech. A wrong guess heals
    /// by itself, since the floor falls quickly in the next quiet moment.
    public func learnNoise(_ rms: Float) { noiseFloor = min(max(noiseFloor, rms), 0.015) }

    public func process(_ samples: [Float]) -> VadFrame {
        if samples.isEmpty { return VadFrame(voiced: false, rms: 0, probability: 0, utteranceEnded: false) }
        var sumSquares: Float = 0
        for s in samples { sumSquares += s * s }
        let rms = (sumSquares / Float(samples.count)).squareRoot()

        // Sensitive threshold that works cleanly on USB & built-in laptop mics
        let threshold = min(max(noiseFloor * 2.1 + 0.0015, 0.0020), 0.025)

        if rms >= threshold {
            speechFrames += 1
            silenceFrames = 0
            // Trigger immediately on the first voiced frame (backed by 384ms pre-speech ring buffer)
            isInSpeech = true
            return VadFrame(voiced: true, rms: rms, probability: 1, utteranceEnded: false)
        }
        // Asymmetric ambient floor tracking: drop down quickly in silence, rise very slowly in steady hum
        if rms < noiseFloor {
            noiseFloor = min(max(noiseFloor * 0.80 + rms * 0.20, 0.0003), 0.015)
        } else if !isInSpeech {
            noiseFloor = min(max(noiseFloor * 0.995 + rms * 0.005, 0.0003), 0.015)
        }

        var ended = false
        if isInSpeech {
            silenceFrames += 1
            if silenceFrames >= silenceLimitFrames {
                isInSpeech = false
                speechFrames = 0
                silenceFrames = 0
                ended = true
            }
        } else {
            speechFrames = 0
        }
        return VadFrame(voiced: false, rms: rms, probability: 0, utteranceEnded: ended)
    }
}
