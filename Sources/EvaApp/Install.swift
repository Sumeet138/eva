// Voice setup. Uses Apple's
// on-device speech recognition, so "installed" means the system can do it and permission is given.
import AVFoundation
import EvaCore
import Foundation
import Speech

public enum VoicePermission: Equatable, Sendable {
    case notDetermined, granted, denied, restricted
}

public struct VoiceSetupStatus: Equatable, Sendable {
    public var microphone: VoicePermission
    public var speech: VoicePermission
    public var onDevice: Bool

    public init(microphone: VoicePermission, speech: VoicePermission, onDevice: Bool) {
        self.microphone = microphone
        self.speech = speech
        self.onDevice = onDevice
    }

    public var installed: Bool { microphone == .granted && speech == .granted && onDevice }

    /// Whether asking would show a system prompt.
    public var needsPrompt: Bool { microphone == .notDetermined || speech == .notDetermined }

    /// What is missing, or `nil` when voice is ready.
    public var problem: String? {
        if !onDevice {
            return "On-device speech recognition is not available. Turn on Dictation in System Settings > Keyboard."
        }
        if microphone == .denied || microphone == .restricted {
            return "Microphone access is not allowed. Enable it in System Settings > Privacy & Security > Microphone."
        }
        if speech == .denied || speech == .restricted {
            return "Speech recognition is not allowed. Enable it in System Settings > Privacy & Security > Speech Recognition."
        }
        if needsPrompt { return "Allow the microphone and speech recognition to use voice." }
        return nil
    }
}

public enum VoiceSetup {
    public static func configure(_ config: inout VoiceConfig) {
        config.enabled = true
    }

    /// Reads the current state. Never shows a permission prompt.
    public static func status() -> VoiceSetupStatus {
        let microphone: VoicePermission = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .denied: .denied
        case .restricted: .restricted
        default: .notDetermined
        }
        let speech: VoicePermission = switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .granted
        case .denied: .denied
        case .restricted: .restricted
        default: .notDetermined
        }
        // The same choice `SpeechFrameworkTranscriber` makes.
        let onDevice = [Locale.current, Locale(identifier: "en-US")].contains {
            SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true
        }
        return VoiceSetupStatus(microphone: microphone, speech: speech, onDevice: onDevice)
    }

    /// Takes the place of the voice pack download: shows the system prompts that are still undecided,
    /// then throws if voice still cannot work.
    public static func requestPermissions() async throws {
        // Asking without a usage description kills the process.
        for key in ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"] {
            guard Bundle.main.object(forInfoDictionaryKey: key) != nil else {
                throw EvaError("This build has no \(key), so permission cannot be requested.")
            }
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            await withCheckedContinuation { done in
                SFSpeechRecognizer.requestAuthorization { @Sendable _ in done.resume() }
            }
        }
        if let problem = status().problem { throw EvaError(problem) }
    }
}
