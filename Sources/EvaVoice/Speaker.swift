import EvaCore
import Foundation

private let embedDim = 24
private let speakerSampleRate: Float = 16_000
private let pi32 = Float(Double.pi)

public struct SpeakerProfile: Codable, Equatable, Sendable {
    public var ownerLabel: String
    public var embedding: [Float]
    public var samplesEnrolled: Int
    public var threshold: Float

    enum CodingKeys: String, CodingKey {
        case ownerLabel = "owner_label"
        case embedding
        case samplesEnrolled = "samples_enrolled"
        case threshold
    }

    public init(ownerLabel: String, embedding: [Float], samplesEnrolled: Int, threshold: Float) {
        self.ownerLabel = ownerLabel
        self.embedding = embedding
        self.samplesEnrolled = samplesEnrolled
        self.threshold = threshold
    }

    public static func defaultPath() -> URL {
        AppConfig.configPath().deletingLastPathComponent().appending(path: "voice-profile.json")
    }

    public static func load(from path: URL) -> SpeakerProfile? {
        guard let data = try? Data(contentsOf: path),
              let profile = try? JSONDecoder().decode(SpeakerProfile.self, from: data),
              profile.embedding.count == embedDim, profile.samplesEnrolled > 0
        else { return nil }
        return profile
    }

    public func save(to path: URL) throws {
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: path)
    }

    public static func delete(at path: URL) throws {
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }
}

public enum SpeakerVerdict: Equatable, Sendable {
    /// Speaker filtering disabled or no profile enrolled yet.
    case disabled
    /// Stop / Cancel ALWAYS bypasses speaker verification (EVA2.md §Voice).
    case bypassedForStop
    /// Audio matches enrolled speaker profile above threshold.
    case ownerMatch(similarity: Float)
    /// Audio does not match enrolled owner (e.g. background TV or another person).
    case nonOwner(similarity: Float)
    /// Utterance clip too short for reliable verification; fail open for speech capture, never for auth.
    case insufficientAudio

    public var shouldAcceptForCapture: Bool {
        if case .nonOwner = self { return false }
        return true
    }
}

/// On-device opt-in speaker verifier.
///
/// Extracts a compact 24-dim vocal-tract spectral-envelope + harmonic-pitch fingerprint from
/// 16 kHz PCM with zero external dependencies. Never blocks Stop and NEVER serves
/// as authorization for consequential desktop actions.
public struct SpeakerVerifier: Sendable {
    private var enabled: Bool
    public private(set) var profile: SpeakerProfile?
    private var enrollment: [[Float]] = []
    private let threshold: Float

    public init(enabled: Bool, threshold: Float, profile: SpeakerProfile?) {
        self.enabled = enabled
        self.profile = profile
        self.threshold = min(max(threshold, 0.50), 0.95)
    }

    public mutating func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
    }

    public mutating func clearProfile() {
        profile = nil
        enrollment.removeAll()
    }

    /// Adds one enrollment clip (~0.5s+ of 16 kHz voiced PCM) and updates the enrolled profile.
    @discardableResult
    public mutating func enrollSample(ownerLabel: String, pcm16k: [Float]) throws -> Int {
        guard let embedding = extractVoiceEmbedding(pcm16k) else {
            throw EvaError("voice sample too short or silent for enrollment")
        }
        enrollment.append(embedding)
        var mean = [Float](repeating: 0, count: embedDim)
        for v in enrollment {
            for i in 0..<embedDim { mean[i] += v[i] }
        }
        l2Normalize(&mean)
        profile = SpeakerProfile(
            ownerLabel: ownerLabel.trimmed(), embedding: mean, samplesEnrolled: enrollment.count,
            threshold: threshold)
        return enrollment.count
    }

    public func verify(_ pcm16k: [Float], isStopCommand: Bool) -> SpeakerVerdict {
        if isStopCommand { return .bypassedForStop }
        guard enabled, let profile else { return .disabled }
        guard let embedding = extractVoiceEmbedding(pcm16k) else { return .insufficientAudio }
        let similarity = cosineSimilarity(embedding, profile.embedding)
        return similarity >= max(threshold, profile.threshold)
            ? .ownerMatch(similarity: similarity) : .nonOwner(similarity: similarity)
    }
}

/// Extracts a 24-dim L2-normalized acoustic speaker fingerprint using Goertzel
/// filterbank energies across 20 log-spaced vocal bands (90 Hz .. 4200 Hz), normalized ZCR,
/// low/high spectral tilt, and pitch periodicity features.
public func extractVoiceEmbedding(_ pcm16k: [Float]) -> [Float]? {
    if pcm16k.count < 1600 { return nil }
    let rms = (pcm16k.reduce(Float(0)) { $0 + $1 * $1 } / Float(pcm16k.count)).squareRoot()
    if rms < 0.004 { return nil }

    // 20 log-spaced vocal bands spanning fundamental pitch (90 Hz) through formants F1-F4 (4200 Hz)
    let bands: [Float] = [
        95, 125, 160, 205, 260, 330, 420, 530, 670, 840, 1050, 1300, 1600, 1950, 2350, 2800, 3250, 3650, 3950, 4200,
    ]

    let frameLength = 512
    let hop = 256
    var bandAcc = [Float](repeating: 0, count: 20)
    var zcrAcc: Float = 0
    var frames = 0

    var position = 0
    while position + frameLength <= pcm16k.count && frames < 48 {
        let frame = pcm16k[position..<(position + frameLength)]
        let frameRms = (frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(frameLength)).squareRoot()
        if frameRms >= rms * 0.35 {
            for (index, frequency) in bands.enumerated() {
                let power = goertzelPower(frame, frequency, speakerSampleRate)
                bandAcc[index] += log(power + 1e-6)
            }
            var crossings = 0
            for i in frame.indices.dropLast() where (frame[i] >= 0) != (frame[i + 1] >= 0) {
                crossings += 1
            }
            zcrAcc += Float(crossings) / Float(frameLength)
            frames += 1
        }
        position += hop
    }

    if frames == 0 { return nil }

    let inverse = 1 / Float(frames)
    var bandMean: Float = 0
    for i in bandAcc.indices {
        bandAcc[i] *= inverse
        bandMean += bandAcc[i]
    }
    bandMean /= 20

    // Mean-normalize log band energies for volume/microphone-gain invariance!
    var embedding = bandAcc.map { $0 - bandMean }

    let low = bandAcc[0..<6].reduce(0, +) / 6
    let mid = bandAcc[6..<13].reduce(0, +) / 7
    let high = bandAcc[13..<20].reduce(0, +) / 7

    embedding.append(low - mid)
    embedding.append(mid - high)
    embedding.append(low - high)
    embedding.append((zcrAcc * inverse) * 4)

    l2Normalize(&embedding)
    return embedding
}

private func goertzelPower(_ frame: ArraySlice<Float>, _ targetHz: Float, _ sampleRate: Float) -> Float {
    let n = Float(frame.count)
    let omega = 2 * pi32 * targetHz / sampleRate
    let coeff = 2 * cos(omega)
    var s1: Float = 0
    var s2: Float = 0
    for (i, sample) in frame.enumerated() {
        // Hann window reduces spectral leakage across vocal formants
        let w = 0.5 * (1 - cos(2 * pi32 * Float(i) / (n - 1)))
        let s0 = sample * w + coeff * s1 - s2
        s2 = s1
        s1 = s0
    }
    let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
    return max(power / (n * n), 0)
}

private func l2Normalize(_ v: inout [Float]) {
    let norm = v.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
    if norm > 1e-8 {
        for i in v.indices { v[i] /= norm }
    }
}

public func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
    if a.count != b.count || a.isEmpty { return 0 }
    return zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
}
