import Foundation

/// Stateful, anti-aliased windowed-sinc resampler that converts arbitrary-rate interleaved
/// microphone callbacks (e.g. 48 kHz / 44.1 kHz stereo) into clean 16 kHz mono Float PCM
/// with continuous phase across callback boundaries (zero clicks, zero aliasing).
public final class Resampler16k {
    private enum ChannelLock {
        case single(Int)
        case mix
    }

    private let srcRate: Int
    private let channels: Int
    private let step: Double
    private var phase: Double
    /// Rolling mono input history to support the windowed-sinc kernel across chunks
    private var buf: [Float]
    private let halfTaps: Int
    private let cutoffRatio: Double
    /// Sticky mono-in-stereo channel lock (determined once after 200ms of audio, never flipping per callback!)
    private var lockedChannel: ChannelLock?
    private var calibFrames = 0
    private var calibE0 = 0.0
    private var calibE1 = 0.0
    /// 1-pole 80 Hz DC-blocking high-pass filter state on the 16 kHz output
    private var hpPrevX: Float = 0
    private var hpPrevY: Float = 0

    public init(sampleRate: Int, channels: Int) {
        srcRate = max(sampleRate, 8000)
        self.channels = max(channels, 1)
        step = Double(srcRate) / 16000.0
        // Cutoff at 0.90 of the Nyquist limit of the lower rate to eliminate aliasing cleanly
        cutoffRatio = srcRate > 16000 ? 0.90 / step : 0.95
        halfTaps = 8  // 17-tap Hann-windowed sinc kernel
        phase = Double(halfTaps)
        buf = [Float](repeating: 0, count: halfTaps * 2)
        lockedChannel = self.channels == 1 ? .single(0) : nil
    }

    private func highpass16k(_ x: Float) -> Float {
        // 1-pole DC blocker / ~80 Hz high-pass at 16 kHz (R = 0.969) removes analog mic DC bias & 50/60 Hz hum
        let y = 0.969 * (hpPrevY + x - hpPrevX)
        hpPrevX = x
        hpPrevY = y.isFinite ? y : 0
        return clampUnit(hpPrevY)
    }

    private func clampUnit(_ s: Float) -> Float { min(max(s, -1), 1) }
    private func sanitize(_ s: Float) -> Float { s.isFinite ? clampUnit(s) : 0 }

    public func pushInterleaved(_ interleaved: [Float]) -> [Float] {
        let frames = interleaved.count / channels
        if frames == 0 { return [] }

        // Fast-path when mic is already 16 kHz mono
        if srcRate == 16000 && channels == 1 {
            return interleaved.map { highpass16k(sanitize($0)) }
        }

        // Convert interleaved multi-channel to clean mono with ZERO per-callback channel flipping.
        buf.reserveCapacity(buf.count + frames)
        if channels == 1 {
            for s in interleaved { buf.append(sanitize(s)) }
        } else {
            if lockedChannel == nil {
                for i in 0..<frames {
                    let s0 = Double(interleaved[i * channels])
                    let s1 = Double(interleaved[i * channels + 1])
                    if s0.isFinite { calibE0 += s0 * s0 }
                    if s1.isFinite { calibE1 += s1 * s1 }
                }
                calibFrames += frames
                // Lock channel mode once after ~200ms of audio so we never inject 100 Hz switching clicks
                if calibFrames >= max(srcRate / 5, 1600) {
                    if calibE1 > 1e-9 && calibE0 < calibE1 * 1e-4 {
                        lockedChannel = .single(1)
                    } else if calibE0 > 1e-9 && calibE1 < calibE0 * 1e-4 {
                        lockedChannel = .single(0)
                    } else {
                        lockedChannel = .mix
                    }
                }
            }
            let mode = lockedChannel ?? .mix
            for i in 0..<frames {
                let v: Float
                switch mode {
                case .single(let c):
                    v = interleaved[i * channels + c]
                case .mix:
                    var sum: Float = 0
                    for c in 0..<channels { sum += interleaved[i * channels + c] }
                    v = sum / Float(channels)
                }
                buf.append(sanitize(v))
            }
        }

        if srcRate == 16000 {
            let start = halfTaps * 2
            let raw = buf[start...].map { highpass16k($0) }
            buf.removeSubrange(start...)
            return raw
        }

        var out: [Float] = []
        out.reserveCapacity(Int((Double(frames) / step).rounded(.up)) + 2)
        let limit = Double(max(buf.count - (halfTaps + 1), 0))
        let winDenom = Double(halfTaps) + 1.0

        while phase < limit {
            let center = Int(phase.rounded(.down))
            let frac = phase - Double(center)
            var acc = 0.0
            var norm = 0.0

            for k in -halfTaps...halfTaps {
                let x = Double(k) - frac
                var sinc = 1.0
                if abs(x) >= 1e-9 {
                    let arg = Double.pi * cutoffRatio * x
                    sinc = sin(arg) / arg
                }
                // Hann window over [-halfTaps-1, +halfTaps+1]
                let w = 0.5 * (1.0 + cos(Double.pi * x / winDenom))
                let coeff = sinc * w
                acc += Double(buf[center + k]) * coeff
                norm += coeff
            }

            let sample: Float = abs(norm) > 1e-9 ? Float(acc / norm) : 0
            out.append(highpass16k(clampUnit(sample)))
            phase += step
        }

        // Keep only the required lookback tail in `buf` and shift `phase` accordingly
        let consume = max(Int(phase.rounded(.down)) - halfTaps, 0)
        if consume > 0 && consume < buf.count {
            buf.removeFirst(consume)
            phase -= Double(consume)
        }

        return out
    }
}
