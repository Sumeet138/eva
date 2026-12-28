import Foundation

/// Plays a recording into the voice engine at the speed of speech, then silence, as an open microphone
/// would. It lets the whole voice path be tested and timed without a microphone or a person speaking.
public final class FileAudioInput: AudioInput, @unchecked Sendable {
    /// 32 ms of 16 kHz audio, the size the microphone delivers.
    static let chunk = 512

    private let samples: [Float]
    private let leadSilenceMs: Int
    private let lock = NSLock()
    /// Changes on every start and stop, so an older playback ends.
    private var generation = 0

    /// `samples` are 16 kHz mono.
    public init(samples: [Float], leadSilenceMs: Int = 200) {
        self.samples = samples
        self.leadSilenceMs = leadSilenceMs
    }

    public func start(
        preferredDevice: String?,
        onChunk: @escaping @Sendable ([Float]) -> Void,
        onStop: @escaping @Sendable () -> Void
    ) throws -> AudioInputInfo {
        let mine = lock.withLock { () -> Int in
            generation += 1
            return generation
        }
        let lead = [Float](repeating: 0, count: leadSilenceMs * 16)
        let audio = lead + samples
        let thread = Thread { [weak self] in
            let silence = [Float](repeating: 0, count: Self.chunk)
            let step = Double(Self.chunk) / 16_000
            let began = Date()
            var sent = 0
            while let self, self.lock.withLock({ self.generation }) == mine {
                let at = sent * Self.chunk
                onChunk(at < audio.count ? Array(audio[at..<min(at + Self.chunk, audio.count)]) : silence)
                sent += 1
                // Paced against the start, so a slow listener does not stretch the recording.
                let wait = began.addingTimeInterval(Double(sent) * step).timeIntervalSinceNow
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
        }
        thread.name = "eva-file-audio"
        thread.start()
        return AudioInputInfo(deviceName: preferredDevice ?? "Recording", sampleRate: 16_000, channels: 1)
    }

    public func stop() {
        lock.withLock { generation += 1 }
    }
}
