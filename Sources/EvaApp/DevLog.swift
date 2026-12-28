import EvaAgent
import EvaCore
import EvaVoice
import Foundation

/// A running record of what Eva hears, decides and does, one line per event, for development.
/// Follow it with `tail -f` on `DevLog.path`. Each line starts with the clock time and the time
/// since the line before, so a stall shows up as a large gap.
final class DevLog: @unchecked Sendable {
    static let path = AppConfig.configPath().deletingLastPathComponent().appendingPathComponent("logs/dev.log")
    /// Above this size the log is set aside as `dev.log.1` at launch and a new one is started.
    private static let limit = 5 * 1024 * 1024

    private let queue = DispatchQueue(label: "eva-dev-log")
    private var file: FileHandle?
    private var last = Date()
    private var tasks: [Task<Void, Never>] = []
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    func start(hub: SteeringHub, traces: TraceStore, voice: @escaping () -> VoiceUiState, status: @escaping () -> LiveStatus) {
        let path = Self.path
        let manager = FileManager.default
        try? manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? manager.attributesOfItem(atPath: path.path))?[.size] as? Int, size > Self.limit {
            let old = path.appendingPathExtension("1")
            try? manager.removeItem(at: old)
            try? manager.moveItem(at: path, to: old)
        }
        if !manager.fileExists(atPath: path.path) { manager.createFile(atPath: path.path, contents: nil) }
        file = try? FileHandle(forWritingTo: path)
        _ = try? file?.seekToEnd()
        write("APP", "Eva \(evaVersion) started")

        // What the user said or typed, as the agent receives it.
        let events = hub.subscribe()
        tasks.append(Task { [weak self] in
            for await event in events {
                guard let self else { return }
                var parts = ["\(event.source)", event.isFinal ? "final" : "partial", "signal=\(event.signal)", "rev=\(event.revision)"]
                if let utterance = event.utterance { parts.append("utterance=\(utterance)") }
                if let onset = event.speechOnsetMs { parts.append("speech-began=\(onset)ms") }
                self.write("HEARD", parts.joined(separator: " ") + " \"\(Self.short(event.text))\"")
            }
        })

        // Every step of a task: model turns, tools, results, errors.
        let updates = traces.subscribe()
        tasks.append(Task { [weak self] in
            for await update in updates {
                guard let self else { return }
                let event = update.event
                var line = "step \(event.step) \(event.kind.debugName): \(Self.short(event.title))"
                if let duration = event.durationMs { line += " (\(duration) ms)" }
                if let tool = event.toolName { line += " tool=\(tool) \(Self.short(event.toolArgs?.jsonString ?? "", 160))" }
                if event.kind.debugName.contains("Error") || event.kind.debugName.contains("Completed") {
                    line += " | \(Self.short(event.content, 220))"
                }
                self.write("TASK", line)
            }
        })

        // The microphone and the agent's state, sampled five times a second and written on change.
        tasks.append(Task { [weak self] in
            var listening = false, partial = "", heard = "", ready = false, error: String?
            var running = false, activity = "", statusText = ""
            var loud = false, loudSince = Date(), levelNoted = Date()
            var usageAt = Date(), cpuSeconds = Self.cpuSeconds()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self else { return }
                let v = voice(), s = status()
                // Eva's own processor and memory use: every 2 s during a task, every 15 s at rest.
                let sinceUsage = Date().timeIntervalSince(usageAt)
                if sinceUsage >= (s.running || v.listening ? 2 : 15) {
                    let now = Self.cpuSeconds()
                    let percent = (now - cpuSeconds) / sinceUsage * 100
                    self.write("USE", String(format: "cpu %.1f%% of one core, memory %.0f MB", percent, Self.memoryMegabytes()))
                    usageAt = Date()
                    cpuSeconds = now
                }
                if v.ready != ready { ready = v.ready; self.write("VOICE", ready ? "ready (\(v.backendLabel), mic \(v.micName))" : "not ready") }
                if v.listening != listening { listening = v.listening; self.write("VOICE", listening ? "listening ON" : "listening OFF") }
                if v.lastError != error { error = v.lastError; if let error { self.write("VOICE", "error: \(Self.short(error))") } }
                if v.partialTranscript != partial {
                    partial = v.partialTranscript
                    if !partial.isEmpty { self.write("VOICE", "transcript so far \"\(Self.short(partial))\"") }
                }
                if v.lastHeard != heard { heard = v.lastHeard; if !heard.isEmpty { self.write("VOICE", "utterance ended \"\(Self.short(heard))\"") } }
                if listening {
                    // Sound level: when it stays high the detector thinks someone is still speaking.
                    let isLoud = v.rmsLevel > 0.02
                    if isLoud != loud {
                        if !isLoud { self.write("VOICE", String(format: "sound stopped after %.1f s", Date().timeIntervalSince(loudSince))) }
                        loud = isLoud
                        loudSince = Date()
                        if isLoud { self.write("VOICE", String(format: "sound started (level %.3f)", v.rmsLevel)) }
                    } else if isLoud, Date().timeIntervalSince(levelNoted) > 2 {
                        levelNoted = Date()
                        self.write("VOICE", String(format: "still sound after %.1f s (level %.3f)", Date().timeIntervalSince(loudSince), v.rmsLevel))
                    }
                }
                if s.running != running { running = s.running; self.write("AGENT", running ? "task running" : "task ended") }
                let nowActivity = "\(s.activity)"
                if nowActivity != activity { activity = nowActivity; self.write("AGENT", "activity \(activity)") }
                if s.statusText != statusText { statusText = s.statusText; if !statusText.isEmpty { self.write("AGENT", "status \"\(Self.short(statusText))\"") } }
            }
        })
    }

    func note(_ area: String, _ text: String) { write(area, text) }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        write("APP", "Eva quit")
        queue.sync { try? file?.close(); file = nil }
    }

    private func write(_ area: String, _ text: String) {
        let now = Date()
        queue.async { [self] in
            let gap = now.timeIntervalSince(last)
            last = now
            let flag = gap >= 2 ? "  <-- \(String(format: "%.1f", gap)) s gap" : ""
            let line = "\(clock.string(from: now)) +\(String(format: "%6.3f", gap))s \(area.padding(toLength: 5, withPad: " ", startingAt: 0)) \(text)\(flag)\n"
            try? file?.write(contentsOf: Data(line.utf8))
        }
    }

    /// Processor time this process has used so far, in seconds.
    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// The memory macOS charges to this process, the figure Activity Monitor shows.
    private static func memoryMegabytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// One line, cut to a readable length.
    private static func short(_ text: String, _ limit: Int = 120) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? line.prefix(limit) + "…" : line
    }
}
