import AVFoundation
import EvaCore
import Foundation
import Speech

/// Joins the segments of one utterance. On-device recognition can finish a segment at a pause and
/// start its next partial from nothing, which would otherwise drop the earlier words.
struct TranscriptAccumulator {
    private var committed = ""
    private var active = ""

    var text: String {
        [committed, active].filter { !$0.isEmpty }.joined(separator: " ")
    }

    mutating func update(_ transcript: String, segmentEnded: Bool) {
        let segment = withoutRepeatedStart(transcript.trimmed())
        active = segment
        if segmentEnded {
            committed = text
            active = ""
        }
    }

    /// A cumulative recognizer repeats everything that is committed. After a pause it can also start again a few
    /// words back: "Open calculator 25×4", then "25×4".
    private func withoutRepeatedStart(_ segment: String) -> String {
        let old = Self.words(committed), new = Self.words(segment)
        for count in stride(from: min(old.count, new.count), to: 0, by: -1)
        where old.suffix(count).map(\.text) == new.prefix(count).map(\.text) {
            // One word, or one digit several times, can be said twice on purpose.
            guard count == old.count || Set(new.prefix(count).map(\.text)).count > 1 else { continue }
            let rest = segment.unicodeScalars.dropFirst(new[count - 1].end)
            return String(String.UnicodeScalarView(rest.drop { $0.properties.isWhitespace || ".,!?".unicodeScalars.contains($0) }))
        }
        return segment
    }

    /// Lowercase words and where each ends, in scalars. "×" and "times" count as "x", since the spelling can change.
    private static func words(_ text: String) -> [(text: String, end: Int)] {
        var words: [(text: String, end: Int)] = [], word = ""
        func close(_ end: Int) {
            if !word.isEmpty { words.append((word == "times" ? "x" : word, end)) }
            word = ""
        }
        for (i, scalar) in text.lowercased().unicodeScalars.enumerated() {
            if scalar.isAlphanumeric || scalar == "'" {
                word.unicodeScalars.append(scalar)
            } else {
                close(i)
                if scalar == "×" { words.append(("x", i + 1)) }
            }
        }
        close(text.lowercased().scalarCount)
        return words
    }
}

/// `Transcriber` on Apple's `Speech` framework. Audio never leaves the Mac.
public final class SpeechFrameworkTranscriber: Transcriber, @unchecked Sendable {
    private let recognizer: SFSpeechRecognizer
    private let format: AVAudioFormat
    private let condition = NSCondition()

    // Guarded by `condition`.
    private var generation = 0
    private var transcript = TranscriptAccumulator()
    private var finished = false
    private var failure: Error?

    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    public let label: String

    /// Uses the system language when it can be recognized on device, otherwise US English.
    /// Asks for speech recognition permission if it was never decided, so never call this on the main thread.
    public init(locale: Locale? = nil) throws {
        try Self.authorize()
        let candidates = locale.map { [$0] } ?? [Locale.current, Locale(identifier: "en-US")]
        guard let recognizer = candidates.lazy
            .compactMap({ SFSpeechRecognizer(locale: $0) })
            .first(where: { $0.supportsOnDeviceRecognition })
        else {
            throw EvaError("On-device speech recognition is not available. Turn on Dictation in System Settings > Keyboard.")
        }
        guard recognizer.isAvailable else { throw EvaError("Speech recognition is not available right now.") }
        // Callbacks default to the main queue, which a command-line run never services.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        recognizer.queue = queue
        self.recognizer = recognizer
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { throw EvaError("Cannot create the 16 kHz audio format.") }
        self.format = format
        label = "Apple Speech on-device (\(recognizer.locale.identifier(.bcp47)))"
    }

    deinit { task?.cancel() }

    private static func authorize() throws {
        var status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined {
            // Asking without a usage description kills the process.
            guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
                throw EvaError("This build has no speech recognition usage description, so permission cannot be requested.")
            }
            let done = DispatchSemaphore(value: 0)
            SFSpeechRecognizer.requestAuthorization { _ in done.signal() }
            _ = done.wait(timeout: .now() + 120)
            status = SFSpeechRecognizer.authorizationStatus()
        }
        guard status == .authorized else {
            throw EvaError("Speech recognition is not allowed. Enable it in System Settings > Privacy & Security > Speech Recognition.")
        }
    }

    public func beginStream() throws {
        reset()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        let current = condition.withLock { generation }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.receive(current, result, error)
        }
        self.request = request
    }

    private func receive(_ stream: Int, _ result: SFSpeechRecognitionResult?, _ error: Error?) {
        condition.lock()
        defer { condition.unlock() }
        guard stream == generation else { return }
        if let result {
            transcript.update(
                result.bestTranscription.formattedString, segmentEnded: result.speechRecognitionMetadata != nil)
            if result.isFinal { finished = true }
        }
        if let error {
            failure = error
            finished = true
        }
        condition.broadcast()
    }

    public func feed(_ samples: [Float], voiced: Bool) throws -> String {
        if request == nil { try beginStream() }
        if !samples.isEmpty,
           let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
           let channel = buffer.floatChannelData?[0] {
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
            request?.append(buffer)
        }
        return condition.withLock { transcript.text }
    }

    public func finalize() throws -> String {
        guard let request else { return "" }
        request.endAudio()
        let deadline = Date(timeIntervalSinceNow: 2)
        condition.lock()
        while !finished {
            if !condition.wait(until: deadline) { break }
        }
        let text = transcript.text
        let error = failure
        condition.unlock()
        reset()
        // 1110 is "no speech detected", which is ordinary after a noise.
        if text.isEmpty, let error, (error as NSError).code != 1110 { throw error }
        return text
    }

    public func reset() {
        condition.withLock {
            generation += 1
            transcript = TranscriptAccumulator()
            finished = false
            failure = nil
        }
        task?.cancel()
        task = nil
        request = nil
    }
}
