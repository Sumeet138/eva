import AVFoundation
import CoreAudio
import EvaCore
import Foundation

public struct AudioInputInfo: Equatable, Sendable {
    public var deviceName: String
    public var sampleRate: Int
    public var channels: Int

    public init(deviceName: String, sampleRate: Int, channels: Int) {
        self.deviceName = deviceName
        self.sampleRate = sampleRate
        self.channels = channels
    }
}

/// A source of 16 kHz mono audio.
public protocol AudioInput: AnyObject {
    /// Starts capture from the named device, or the system default when it is missing.
    /// `onStop` reports that capture ended on its own, for example because the device went away.
    func start(
        preferredDevice: String?,
        onChunk: @escaping @Sendable ([Float]) -> Void,
        onStop: @escaping @Sendable () -> Void
    ) throws -> AudioInputInfo
    func stop()
}

/// Microphone capture with `AVAudioEngine`.
public final class MicrophoneInput: AudioInput {
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?

    public init() {}

    deinit { stop() }

    public func start(
        preferredDevice: String?,
        onChunk: @escaping @Sendable ([Float]) -> Void,
        onStop: @escaping @Sendable () -> Void
    ) throws -> AudioInputInfo {
        stop()
        try Self.authorize()
        let engine = AVAudioEngine()
        let input = engine.inputNode

        var device: AudioDevices.Device?
        if let target = preferredDevice?.trimmed(), !target.isEmpty {
            device = AudioDevices.inputs().first { $0.name == target }
            if let device {
                try input.auAudioUnit.setDeviceID(device.id)
            } else {
                voiceLog.warning("Preferred microphone \(target) not found; falling back to system default")
            }
        }
        guard let active = device ?? AudioDevices.defaultInput() else {
            throw EvaError("no default microphone found")
        }
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw EvaError("no default microphone found")
        }

        let resampler = Resampler16k(sampleRate: Int(format.sampleRate), channels: Int(format.channelCount))
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let data = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            let channels = Int(buffer.format.channelCount)
            let stride = buffer.stride
            var interleaved = [Float](repeating: 0, count: frames * channels)
            for c in 0..<channels {
                let source = buffer.format.isInterleaved ? data[0] + c : data[c]
                for i in 0..<frames { interleaved[i * channels + c] = source[i * stride] }
            }
            let mono = resampler.pushInterleaved(interleaved)
            if !mono.isEmpty { onChunk(mono) }
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak engine] _ in
            if engine?.isRunning != true { onStop() }
        }
        self.engine = engine
        do {
            engine.prepare()
            try engine.start()
        } catch {
            stop()
            throw error
        }
        return AudioInputInfo(
            deviceName: active.name, sampleRate: Int(format.sampleRate), channels: Int(format.channelCount))
    }

    public func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    private static func authorize() throws {
        var status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            // Asking without a usage description kills the process.
            guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
                throw EvaError("This build has no microphone usage description, so permission cannot be requested.")
            }
            let done = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in done.signal() }
            _ = done.wait(timeout: .now() + 120)
            status = AVCaptureDevice.authorizationStatus(for: .audio)
        }
        guard status == .authorized else {
            throw EvaError("Microphone access is not allowed. Enable it in System Settings > Privacy & Security > Microphone.")
        }
    }
}

/// CoreAudio device enumeration. Listing devices needs no permission.
enum AudioDevices {
    struct Device {
        var id: AudioDeviceID
        var name: String
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func name(of id: AudioDeviceID) -> String? {
        var property = address(kAudioObjectPropertyName)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var property = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size) == noErr && size > 0
    }

    static func defaultInput() -> Device? {
        var property = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyData(system, &property, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown, let name = name(of: id)
        else { return nil }
        return Device(id: id, name: name)
    }

    static func inputs() -> [Device] {
        var property = address(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &property, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter(hasInput).compactMap { id in name(of: id).map { Device(id: id, name: $0) } }
    }
}

/// Enumerates input microphones (deduplicated, with the system default listed first).
public func listInputDevices() -> [String] {
    var names: [String] = []
    if let device = AudioDevices.defaultInput() { names.append(device.name) }
    for device in AudioDevices.inputs() where !device.name.trimmed().isEmpty && !names.contains(device.name) {
        names.append(device.name)
    }
    return names
}
