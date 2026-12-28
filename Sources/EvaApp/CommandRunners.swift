// The terminal commands.
import AppKit
import EvaAccessibility
import EvaAgent
import EvaCore
import EvaDesktop
import EvaProviders
import EvaVoice
import Foundation

func printError(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

func fail(_ message: String, code: Int32 = 1) -> Never {
    printError("Error: \(message)")
    exit(code)
}

/// Runs `work`, then ends the process. The main thread stays free for main-queue work.
func runToEnd(_ work: @escaping @Sendable () async throws -> Void) -> Never {
    Task.detached {
        do {
            try await work()
            exit(0)
        } catch {
            fail(error.localizedDescription)
        }
    }
    dispatchMain()
}

// MARK: run

/// The goal with the words of `--steer-after` added, unless they already repeat it.
func steeredGoal(_ goal: String, _ extra: String) -> String {
    let (goal, extra) = (goal.trimmed(), extra.trimmed())
    return extra.asciiLowercased().startsWith(goal.asciiLowercased()) ? extra : "\(goal) \(extra)"
}

/// The event that starts `eva run`. With a later steer it is an unfinished sentence.
func firstEvent(_ options: RunOptions) -> SteerEvent {
    let words = options.goal.splitWhitespace().count
    return options.steerAfter == nil
        ? .textFinal(options.goal, words: words)
        : .voicePartial(options.goal, delta: options.goal, words: words).inSession(1).inUtterance(1)
}

/// The main thread draws the overlays, so it has to run its loop while the task works.
@MainActor func runDesktopTask(_ options: RunOptions) -> Never {
    let config = ProviderChoice.forRun(AppConfig.load(), options)
    if let problem = ProviderChoice.problem(config) { fail(problem) }
    guard AX.requestAccess() else { fail(AX.accessHelp) }
    if !requestScreenRecording() {
        printError("Screen Recording is off, so screenshots will fail. Enable it in System Settings > Privacy & Security.")
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task.detached {
        var code: Int32 = 0
        do { try await runCliTask(options, config) } catch {
            printError("Error: \(error.localizedDescription)")
            code = 1
        }
        exit(code)
    }
    app.run()
    exit(0)
}

private func runCliTask(_ options: RunOptions, _ config: AppConfig) async throws {
    let hub = SteeringHub()
    let runtime = EvaRuntime(hub: hub, config: config, showsCursor: config.animateCursor) { action, target, detail in
        requestHumanConfirmationLive(
            ConfirmRequest(action: action, target: target, detail: detail), voice: nil, hub: hub) != .denied
    }
    let harness = runtime.harness
    runtime.watcher.setTaskActive(true)

    let stop = runtime.stopSequence()
    let onEscape: @Sendable () -> Void = {
        print("Stopping…")
        stop.perform()
    }
    let tap = config.takeoverEnabled ? startInputTap(config.hotkeys, onStop: onEscape) : nil
    defer { tap?.stop() }
    let esc = EscMonitor(takeover: config.takeoverEnabled, isRunning: { harness.status().running }, onStop: onEscape)
    // The first Ctrl-C stops the task and lets go of held keys, the second ends the program.
    let interrupt = onSignal(SIGINT, queue: .global(qos: .userInteractive)) {
        if stop.lastStop != nil { exit(130) }
        print("Stopping…")
        stop.perform()
    }
    defer { interrupt.cancel() }

    let events = hub.subscribe()
    if let extra = options.steerAfter {
        Task.detached {
            try? await Task.sleep(for: .milliseconds(Int64(clamping: options.steerDelayMs)))
            let full = steeredGoal(options.goal, extra)
            print(">>> [SIMULATED 3-WORD MID-FLIGHT STEER @ \(options.steerDelayMs)ms]: \"\(full)\"")
            hub.send(.voiceFinal(full, words: full.splitWhitespace().count).inSession(1).inUtterance(1))
        }
    }

    print("""
        === Eva Run ===
        Provider: \(config.provider.displayName) | Model: \(config.model) (\(config.reasoningEffort.label))
        Goal: \(options.goal)
        Press Esc \(config.takeoverEnabled ? "twice " : "")to stop.

        """)

    esc.begin()
    let outcome = try await harness.runWithEvents(firstEvent(options), config, events)
    esc.end()
    runtime.watcher.setTaskActive(false)

    if let run = runtime.traces.getRun(outcome.runId) {
        let markdown = run.toMarkdown()
        print(markdown)
        if let path = options.traceOut {
            try Data(markdown.utf8).write(to: URL(filePath: path))
            print("Saved trace to \(path)")
        }
    }
    await runtime.providers.shutdownAll()
    if !outcome.success { throw EvaError(outcome.summary) }
}

/// Replaces the default action of a signal. The empty handler, unlike `SIG_IGN`, is not passed on to
/// the command-line tools Eva starts.
func onSignal(_ number: Int32, queue: DispatchQueue, _ action: @escaping @Sendable () -> Void) -> DispatchSourceSignal {
    signal(number) { _ in }
    let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
    source.setEventHandler(handler: action)
    source.resume()
    return source
}

// MARK: Checks

func runUiaDump(_ maxNodes: Int) async throws {
    guard AX.trusted() else { throw EvaError(AX.accessHelp) }
    // Windows of apps the user has excluded are never read, here as in a task.
    let engine = UiaEngine.start()
    engine.setExcludedApps(AppConfig.load().excludedApps)
    let snap = try await engine.snapshotForeground(maxNodes: maxNodes)
    let compact = snap.toCompactPrompt(maxNodes: maxNodes)
    let size = compact.utf8.count
    print(compact)
    print("--- Summary: \(size) chars (~\((size + 3) / 4) tokens), \(snap.nodes.count) nodes, captured in \(snap.capturedMs)ms ---")
}

private func padded(_ text: String, _ width: Int) -> String {
    text + String(repeating: " ", count: max(0, width - text.count))
}

func providerLine(_ p: ProviderStatus) -> String {
    let signedIn = p.signedIn.map { $0 ? "yes" : "no" } ?? "unknown"
    return "- \(padded(p.label, 22)) | installed=\(padded(p.installed ? "yes" : "no", 3)) | signed_in=\(padded(signedIn, 7))"
        + " | protocol=\(padded(p.transport, 18)) | models=\(padded(String(p.models.count), 2)) (\(p.source))"
        + " | \(p.executablePath ?? p.loginCommand)"
}

func runProvidersProbe(discover: Bool) async {
    print("Probing BYOS subscription CLIs (live_discover=\(discover))...")
    for p in await probeAllProviders(liveDiscover: discover) {
        print(providerLine(p))
        if discover, p.installed {
            print("    sample models: \(p.models.prefix(6).map(\.id).joined(separator: ", "))")
        }
    }
}

func runNetCheck() async {
    let snap = await NetworkMonitor().probe(force: true)
    print("Network status: \(snap.status)")
    if let badge = snap.notchBadge { print("Notch badge:    \(badge)") }
    if let prompt = snap.userPrompt { print("User prompt:    \(prompt)") }
}

// MARK: Speech

struct WavAudio {
    /// 16 kHz mono.
    var samples: [Float]
    var sampleRate: Int
    var channels: Int
}

/// Minimal RIFF/WAVE PCM16 loader piped through the exact `Resampler16k` the microphone uses, in 10 ms parts.
func loadPcm16Wav(_ data: Data) throws -> WavAudio {
    let bytes = [UInt8](data)
    func tag(_ at: Int) -> String { String(decoding: bytes[at..<at + 4], as: UTF8.self) }
    func number(_ at: Int, _ size: Int) -> Int { (0..<size).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } }
    guard bytes.count >= 44, tag(0) == "RIFF", tag(8) == "WAVE" else { throw EvaError("not a valid RIFF/WAVE file") }

    var (rate, channels, bits) = (16_000, 1, 16)
    var pcm = bytes[0..<0]
    var at = 12
    while at + 8 <= bytes.count {
        let (id, size) = (tag(at), number(at + 4, 4))
        at += 8
        guard at + size <= bytes.count else { break }
        if id == "fmt ", size >= 16 {
            channels = number(at + 2, 2)
            rate = number(at + 4, 4)
            bits = number(at + 14, 2)
        } else if id == "data" {
            pcm = bytes[at..<at + size]
            break
        }
        at += size + size % 2
    }
    guard bits == 16, !pcm.isEmpty else { throw EvaError("expected 16-bit PCM WAV (got \(bits) bits)") }
    guard rate > 0, channels > 0 else { throw EvaError("the WAV header has no sample rate or channels") }

    let floats = stride(from: pcm.startIndex, to: pcm.endIndex - 1, by: 2).map {
        Float(Int16(bitPattern: UInt16(pcm[$0]) | UInt16(pcm[$0 + 1]) << 8)) / 32768
    }
    let resampler = Resampler16k(sampleRate: rate, channels: channels)
    let part = max(rate / 100 * channels, channels)
    var samples: [Float] = []
    for start in stride(from: 0, to: floats.count, by: part) {
        samples += resampler.pushInterleaved(Array(floats[start..<min(start + part, floats.count)]))
    }
    return WavAudio(samples: samples, sampleRate: rate, channels: channels)
}

/// `eva test-stt` with Apple's on-device recognition. Blocks.
func runTestStt(_ wav: String?) throws {
    let config = AppConfig.load()
    let clock = ContinuousClock()
    var started = clock.now
    func elapsedMs() -> Int { Int((clock.now - started) / .milliseconds(1)) }

    let engine = try SpeechFrameworkTranscriber()
    print("Loaded \(engine.label) in \(elapsedMs())ms.")
    guard let wav else {
        try engine.beginStream()
        started = clock.now
        let partial = try engine.feed([Float](repeating: 0, count: 1600), voiced: false)
        let fed = elapsedMs()
        print("Streaming feed(100ms PCM) succeeded in \(fed)ms | partial=\"\(partial)\" | final=\"\(try engine.finalize())\"")
        return
    }

    guard let data = try? Data(contentsOf: URL(filePath: wav)) else { throw EvaError("Could not read \(wav)") }
    let audio = try loadPcm16Wav(data)
    print("Streaming WAV '\(wav)' (\(audio.sampleRate)Hz \(audio.channels)ch -> \(audio.samples.count) samples @ 16kHz, "
        + String(format: "%.2f", Double(audio.samples.count) / 16_000) + "s) in 32ms (512-sample) chunks, at the speed of speech...")
    var steerer = IncrementalWordSteerer(stride: config.voice.steerWordStride)
    let vad = SimpleVad(silenceMs: config.voice.vadSilenceMs, frameMs: 32)
    print("VAD engine: \(vad.label)")

    var speaking = false
    var lead: [[Float]] = []
    var last = ""
    started = clock.now
    for index in 0..<(audio.samples.count / 512) {
        let chunk = Array(audio.samples[index * 512..<(index + 1) * 512])
        let time = "[@\((index + 1) * 32)ms audio]"
        // Apple's recognizer answers in its own time, so faster feeding would hide the partials.
        Thread.sleep(forTimeInterval: 0.032)
        let frame = vad.process(chunk)
        if !speaking {
            guard frame.voiced else {
                lead = lead.suffix(11) + [chunk]
                continue
            }
            print("  \(time) speech onset (prob=\(String(format: "%.3f", frame.probability)))")
            try engine.beginStream()
            speaking = true
            if !lead.isEmpty { _ = try engine.feed(lead.flatMap { $0 }, voiced: true) }
        }
        let text = try engine.feed(chunk, voiced: frame.voiced)
        if !text.isEmpty, text != last {
            print("  \(time) partial: \"\(text)\"")
            while case .emitPartial(let full, let delta, let words, let first) =
                steerer.onPartial(text, requireWordBoundary: false) {
                print("  >>> [3-WORD STEER \(first ? "START" : "UPDATE") | \(words) words]: full=\"\(full)\" | new=\"\(delta)\"")
            }
            last = text
        }
        if frame.utteranceEnded {
            print("  \(time) end of speech")
            break
        }
    }
    let final = speaking ? try engine.finalize() : ""
    let chosen = final.trimmed().isEmpty ? last : final
    print("Finalized in \(elapsedMs())ms wall-clock | FINAL: \"\(chosen)\" | STEER: \(steerer.onFinal(chosen))")
}
