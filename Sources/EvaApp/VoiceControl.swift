// Turning the microphone on, with permission asked for the first time it is used.
import EvaCore
import EvaVoice
import Foundation

enum MicrophoneStep: Equatable {
    case stop
    case start
    /// The speech engine could not start at launch, usually because permission was missing.
    case loadAndStart
    case askPermission
    case explain(String)

    static let bareBinary = "Voice needs the Eva app, because macOS gives a program without an app bundle no microphone prompt. Build it with scripts/build-app.sh."

    /// `canAsk` is false for a bare `eva` binary: it has no usage descriptions, and macOS would end it.
    static func next(
        listening: Bool, enabled: Bool, engineReady: Bool, setup: VoiceSetupStatus, canAsk: Bool
    ) -> MicrophoneStep {
        if listening { return .stop }
        if !enabled { return .explain("Voice is turned off in the settings.") }
        if setup.needsPrompt { return canAsk ? .askPermission : .explain(bareBinary) }
        if let problem = setup.problem { return .explain(problem) }
        return engineReady ? .start : .loadAndStart
    }
}

extension VoiceDependencies {
    /// Never asks for permission by itself, so nothing pops up when Eva starts.
    static var withoutPrompts: VoiceDependencies {
        VoiceDependencies(makeTranscriber: { _ in
            if let problem = VoiceSetup.status().problem { throw EvaError(problem) }
            return try SpeechFrameworkTranscriber()
        })
    }
}

func voiceOffMessage(_ reason: String) -> String { "Voice is off. \(reason) Typed commands still work from the menu bar." }
