import Foundation
import Testing

@testable import EvaVoice

private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [[Float]] = []

    func add(_ chunk: [Float]) { lock.withLock { chunks.append(chunk) } }
    var all: [[Float]] { lock.withLock { chunks } }
}

@Suite struct FileAudioInputTests {
    @Test func playsTheRecordingAtTheSpeedOfSpeechThenSilenceUntilStopped() async throws {
        // 0.32 s of sound: ten microphone-sized chunks.
        let input = FileAudioInput(samples: [Float](repeating: 0.5, count: 5120), leadSilenceMs: 0)
        let heard = Heard()
        let began = Date()
        let info = try input.start(preferredDevice: nil, onChunk: heard.add, onStop: {})
        #expect(info.sampleRate == 16_000)

        try await Task.sleep(for: .milliseconds(480))
        input.stop()
        let elapsed = Date().timeIntervalSince(began)
        try await Task.sleep(for: .milliseconds(80))
        let chunks = heard.all

        // One chunk per 32 ms: neither a burst nor a stall.
        let expected = Int(elapsed / 0.032)
        #expect(abs(chunks.count - expected) <= 3)
        #expect(chunks.prefix(10).allSatisfy { $0.allSatisfy { $0 == 0.5 } })
        #expect(chunks.dropFirst(10).allSatisfy { $0.allSatisfy { $0 == 0 } })
        // Nothing arrives after stop.
        try await Task.sleep(for: .milliseconds(100))
        #expect(heard.all.count == chunks.count)
    }
}
