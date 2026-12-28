public struct TimestampedFrame: Equatable, Sendable {
    public var seq: UInt64
    public var timestampMs: UInt64
    public var rms: Float
    public var voiced: Bool
    public var samples: [Float]

    public init(seq: UInt64, timestampMs: UInt64, rms: Float, voiced: Bool, samples: [Float]) {
        self.seq = seq
        self.timestampMs = timestampMs
        self.rms = rms
        self.voiced = voiced
        self.samples = samples
    }
}

/// Ephemeral in-memory timestamped PCM frame ring buffer (EVA2.md §Voice / AmphionLive).
///
/// Preserves ~1.5s of 16 kHz frames across utterance and barge-in boundaries, tracking
/// `lastConsumedSeq` so replaying across an interruption boundary recovers opening words
/// like "no, Ahmed" without ever dropping "no" or duplicating earlier already-transcribed audio.
public struct AudioRingBuffer: Sendable {
    private var frames: [TimestampedFrame] = []
    private let capacity: Int
    private var nextSeq: UInt64 = 1
    public private(set) var lastConsumedSeq: UInt64 = 0

    public init(capacityFrames: Int) {
        capacity = max(capacityFrames, 4)
        frames.reserveCapacity(capacity + 1)
    }

    @discardableResult
    public mutating func push(timestampMs: UInt64, rms: Float, voiced: Bool, samples: [Float]) -> UInt64 {
        let seq = nextSeq
        nextSeq += 1
        if frames.count >= capacity { frames.removeFirst() }
        frames.append(TimestampedFrame(seq: seq, timestampMs: timestampMs, rms: rms, voiced: voiced, samples: samples))
        return seq
    }

    public mutating func markConsumed(_ seq: UInt64) {
        lastConsumedSeq = max(lastConsumedSeq, seq)
    }

    public var count: Int { frames.count }
    public var isEmpty: Bool { frames.isEmpty }

    /// Returns only unconsumed frames (`seq > lastConsumedSeq`), capped to the newest `maxFrames`,
    /// and marks them consumed so a subsequent replay can never double-feed the same audio.
    public mutating func takeUnconsumedForReplay(maxFrames: Int) -> [TimestampedFrame] {
        let floor = lastConsumedSeq
        let slice = Array(frames.filter { $0.seq > floor }.suffix(max(maxFrames, 1)))
        if let last = slice.last { markConsumed(last.seq) }
        return slice
    }

    /// Flattens unconsumed replay frames into a contiguous 16 kHz PCM vector ready for STT feeding.
    public mutating func takeUnconsumedPcm(maxFrames: Int) -> [Float] {
        takeUnconsumedForReplay(maxFrames: maxFrames).flatMap(\.samples)
    }

    /// Returns true only when recent frames contain sustained voiced speech (preventing brief
    /// ambient bangs, keyboard clacks, or transient background noises from triggering interruption).
    public func hasSustainedSpeech(lookbackFrames: Int, minVoiced: Int, minRms: Float) -> Bool {
        frames.suffix(max(lookbackFrames, 1)).filter { $0.voiced && $0.rms >= minRms }.count >= max(minVoiced, 1)
    }

    /// Clears ephemeral audio memory (never touches disk).
    public mutating func clear() {
        frames.removeAll()
    }
}
