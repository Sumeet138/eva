import EvaCore
import Foundation
import Testing

@testable import EvaVoice

private func synthVoice(_ baseHz: Float, _ f1: Float, _ f2: Float, _ count: Int) -> [Float] {
    (0..<count).map { i in
        let t = Float(i) / 16_000
        let pi = Float(Double.pi)
        return 0.25 * sin(2 * pi * baseHz * t) + 0.18 * sin(2 * pi * f1 * t) + 0.12 * sin(2 * pi * f2 * t)
    }
}

@Suite struct AudioTests {
    @Test func replaysOnlyUnconsumedFramesAcrossInterruptionBoundary() {
        var ring = AudioRingBuffer(capacityFrames: 16)
        let s1 = ring.push(timestampMs: 0, rms: 0.05, voiced: true, samples: [1, 1, 1, 1])
        let s2 = ring.push(timestampMs: 32, rms: 0.06, voiced: true, samples: [2, 2, 2, 2])
        ring.markConsumed(s2)

        // Interruption speech ("no, Ahmed") arrives right across the boundary
        ring.push(timestampMs: 64, rms: 0.08, voiced: true, samples: [3, 3, 3, 3])
        let s4 = ring.push(timestampMs: 96, rms: 0.09, voiced: true, samples: [4, 4, 4, 4])

        let replay = ring.takeUnconsumedForReplay(maxFrames: 12)
        #expect(replay.count == 2)
        #expect(replay[0].samples == [3, 3, 3, 3])
        #expect(replay[1].samples == [4, 4, 4, 4])
        #expect(replay[0].seq > s1)
        #expect(ring.lastConsumedSeq == s4)

        // Replaying again immediately returns ZERO duplicate frames!
        #expect(ring.takeUnconsumedForReplay(maxFrames: 12).isEmpty)
    }

    @Test func ignoresSingleFrameBackgroundTransientForInterruption() {
        var ring = AudioRingBuffer(capacityFrames: 16)
        ring.push(timestampMs: 0, rms: 0.002, voiced: false, samples: [0, 0, 0, 0])
        ring.push(timestampMs: 32, rms: 0.12, voiced: true, samples: [0.2, 0.2, 0.2, 0.2])  // single desk thump
        ring.push(timestampMs: 64, rms: 0.002, voiced: false, samples: [0, 0, 0, 0])
        #expect(!ring.hasSustainedSpeech(lookbackFrames: 6, minVoiced: 3, minRms: 0.015))

        for (ms, rms) in [(96, 0.05), (128, 0.06), (160, 0.05)] as [(UInt64, Float)] {
            ring.push(timestampMs: ms, rms: rms, voiced: true, samples: [0.1, 0.1, 0.1, 0.1])
        }
        #expect(ring.hasSustainedSpeech(lookbackFrames: 6, minVoiced: 3, minRms: 0.015))
    }

    @Test func resamples48kSineTo16kCleanlyAcrossChunkBoundaries() {
        let r = Resampler16k(sampleRate: 48000, channels: 2)
        // Generate 1 second of 1000 Hz sine at 48 kHz stereo, fed in 480-frame (10ms) chunks
        var out: [Float] = []
        for chunkIndex in 0..<100 {
            var chunk: [Float] = []
            for i in 0..<480 {
                let t = Double(chunkIndex * 480 + i) / 48000
                let s = Float(sin(2 * Double.pi * 1000 * t)) * 0.5
                chunk.append(s)
                chunk.append(s)
            }
            out += r.pushInterleaved(chunk)
        }
        // Expect ~16000 output samples and clean non-clipped amplitude ~0.5
        #expect(abs(out.count - 16000) < 40, "got \(out.count) samples")
        let peak = out[200..<15000].map { abs($0) }.max() ?? 0
        #expect(peak > 0.45 && peak < 0.55, "unexpected peak \(peak)")
    }

    @Test func immediateSpeechOnFrameZeroIsDetectedAndEndsAfterSilence() {
        let vad = SimpleVad(silenceMs: 512, frameMs: 32)
        let speech = [Float](repeating: 0.012, count: 512)
        let quiet = [Float](repeating: 0.0004, count: 512)

        let first = vad.process(speech)
        #expect(first.voiced, "speech on very first frame must not be dropped")
        #expect(!first.utteranceEnded)
        #expect(vad.isInSpeech)

        let ended = (0..<20).contains { _ in vad.process(quiet).utteranceEnded }
        #expect(ended, "silence after speech must trigger utterance_ended")
    }

    @Test func enrollsMatchesOwnerRejectsDistinctVoiceAndAlwaysBypassesStop() throws {
        var verifier = SpeakerVerifier(enabled: true, threshold: 0.78, profile: nil)
        let owner1 = synthVoice(125, 520, 1450, 4096)
        let owner2 = synthVoice(130, 540, 1500, 4096)
        let other = synthVoice(260, 920, 2700, 4096)

        #expect(try verifier.enrollSample(ownerLabel: "Ali", pcm16k: owner1) == 1)
        #expect(try verifier.enrollSample(ownerLabel: "Ali", pcm16k: owner2) == 2)

        let vOwner = verifier.verify(owner2, isStopCommand: false)
        if case .ownerMatch = vOwner {} else { Issue.record("\(vOwner)") }

        let vOther = verifier.verify(other, isStopCommand: false)
        if case .nonOwner = vOther {} else { Issue.record("\(vOther)") }
        #expect(!vOther.shouldAcceptForCapture)

        // Stop ALWAYS bypasses speaker verification even for non-owner!
        #expect(verifier.verify(other, isStopCommand: true) == .bypassedForStop)

        // Profile round-trips to disk and deletes cleanly
        let tmp = FileManager.default.temporaryDirectory.appending(path: "eva-spk-\(Uuid().hyphenated).json")
        try #require(verifier.profile).save(to: tmp)
        let loaded = try #require(SpeakerProfile.load(from: tmp))
        #expect(loaded.ownerLabel == "Ali")
        try SpeakerProfile.delete(at: tmp)
        #expect(!FileManager.default.fileExists(atPath: tmp.path))
    }

    @Test func defaultsToSilentSuppressesSelfEchoAndCancelsOnBargeIn() {
        let guardian = SpeechFeedbackGuard()
        #expect(guardian.mode == .silent)
        #expect(guardian.beginUtterance("Draft ready", estimatedDurationMs: 800) == nil)

        guardian.setMode(.brief)
        #expect(
            guardian.beginUtterance("Opened YouTube and found Popular", estimatedDurationMs: 800)
                == "Opened YouTube and found Popular")
        #expect(guardian.isSpeaking)
        #expect(guardian.isLikelySelfEcho("opened youtube", isStopCommand: false))
        // Stop is NEVER suppressed as self-echo!
        #expect(!guardian.isLikelySelfEcho("stop", isStopCommand: true))

        #expect(guardian.cancelOnBargeIn())
        #expect(!guardian.isSpeaking)
        #expect(!guardian.isLikelySelfEcho("opened youtube", isStopCommand: false))
    }
}
