import EvaCore
import Foundation

/// Controls optional spoken feedback (EVA2.md §Voice / AmphionLive). It decides what may be said and
/// suppresses the echo. It does not synthesize audio.
///
/// Defaults strictly to `silent`. When `brief` or `conversational` is explicitly enabled,
/// tracks an echo-suppression window to prevent self-triggering and immediately cancels
/// speech output on user barge-in without delaying desktop execution or listening.
public final class SpeechFeedbackGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var currentMode: VoiceFeedbackMode
    private var speaking = false
    private var lastSpokenText = ""
    private var echoSuppressUntil: ContinuousClock.Instant?
    private var cancelCount: UInt64 = 0

    public init(mode: VoiceFeedbackMode = .silent) {
        currentMode = mode
    }

    public var mode: VoiceFeedbackMode { lock.withLock { currentMode } }

    public func setMode(_ mode: VoiceFeedbackMode) {
        lock.withLock {
            currentMode = mode
            if mode == .silent {
                speaking = false
                echoSuppressUntil = nil
            }
        }
    }

    /// Formats a status/reply according to the active feedback mode (`nil` when silent).
    public func beginUtterance(_ text: String, estimatedDurationMs: UInt64) -> String? {
        lock.withLock {
            let clean = text.trimmed()
            if clean.isEmpty { return nil }
            let spoken: String
            switch currentMode {
            case .silent: return nil
            case .brief: spoken = clean.scalarPrefix(90)
            case .conversational: spoken = clean.scalarPrefix(280)
            }
            speaking = true
            lastSpokenText = spoken
            // Hold a short 350ms post-playback echo tail so room reverb never self-triggers commands
            let hold = min(max(estimatedDurationMs, 200), 12_000) + 350
            echoSuppressUntil = ContinuousClock.now + .milliseconds(Int64(hold))
            return spoken
        }
    }

    public func finishUtterance() {
        lock.withLock {
            speaking = false
            echoSuppressUntil = ContinuousClock.now + .milliseconds(260)
        }
    }

    /// Immediately cancels spoken output when the user interrupts / barges in.
    @discardableResult
    public func cancelOnBargeIn() -> Bool {
        lock.withLock {
            let wasSpeaking = speaking
            speaking = false
            echoSuppressUntil = nil
            if wasSpeaking { cancelCount += 1 }
            return wasSpeaking
        }
    }

    public var isSpeaking: Bool { lock.withLock { speaking } }

    /// Returns true if a heard transcript is likely echo of our own just-spoken output
    /// (never suppresses Stop / Cancel commands!).
    public func isLikelySelfEcho(_ heard: String, isStopCommand: Bool) -> Bool {
        if isStopCommand { return false }
        return lock.withLock {
            let activeWindow = speaking || echoSuppressUntil.map { ContinuousClock.now <= $0 } == true
            if !activeWindow || lastSpokenText.isEmpty { return false }
            let h = heard.trimmed().asciiLowercased()
            let s = lastSpokenText.trimmed().asciiLowercased()
            if h.utf8.count < 4 { return false }
            return s.containsText(h) || h.containsText(s)
        }
    }
}
