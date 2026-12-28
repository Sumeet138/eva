import EvaCore

/// Streaming speech-to-text over 16 kHz mono Float audio, one utterance per stream.
///
/// Everything is called from the voice worker thread. Implementations may decode asynchronously:
/// `feed` returns the newest transcript known at that moment, which may lag the audio.
///
/// A `transcribe.cpp` backend is another conformance, installed through
/// `VoiceDependencies.makeTranscriber`. Callers do not change.
public protocol Transcriber: AnyObject {
    /// Shown in the UI as the active backend.
    var label: String { get }
    /// Starts a new utterance, discarding one still in progress.
    func beginStream() throws
    /// Appends audio and returns the partial transcript of the whole utterance so far.
    /// `voiced` is the caller's speech detection verdict for this chunk.
    @discardableResult
    func feed(_ samples: [Float], voiced: Bool) throws -> String
    /// Ends the utterance and returns its final transcript.
    func finalize() throws -> String
    /// Abandons the utterance.
    func reset()
}

extension Transcriber {
    /// `feed` for callers without a detector of their own.
    @discardableResult
    public func feed(_ samples: [Float]) throws -> String {
        let energy = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(samples.count, 1))
        return try feed(samples, voiced: !samples.isEmpty && energy.squareRoot() >= 0.0022)
    }
}
