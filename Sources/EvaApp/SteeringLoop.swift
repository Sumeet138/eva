// The loop in `run_gui` that turns what the user says or types into runs.
import EvaCore
import EvaVoice
import Foundation

/// One receiver owns both starting and steering: while a run is active it reads the events itself. The
/// previous outcome is always passed on, so mute, Stop, long pauses and model changes keep one session.
struct SteeringLoop<Outcome: Sendable>: Sendable {
    typealias Events = BroadcastReceiver<SteerEvent>

    var isRunning: @Sendable () -> Bool
    /// The microphone was turned on or a sentence began: warm up what the next run needs.
    var prepare: @Sendable () async -> Void
    var lastStop: @Sendable () -> Date?
    var willRun: @Sendable () -> Void
    var run: @Sendable (_ first: SteerEvent, _ previous: Outcome?, _ events: Events) async throws -> Outcome
    var didRun: @Sendable (Result<Outcome, Error>) -> Void

    /// Returns when the hub is gone or the task is cancelled.
    func listen(to events: Events) async {
        var session: Outcome?
        while let event = await events.next() {
            if event.signal == .prepareSession {
                if !isRunning() { Task.detached { [prepare] in await prepare() } }
                continue
            }
            guard event.isUserIntent, !isRunning() else { continue }
            // Left over from before a Stop.
            if let stopped = lastStop(), event.timestamp <= stopped { continue }
            willRun()
            do {
                let outcome = try await run(event, session, events)
                session = outcome
                didRun(.success(outcome))
            } catch {
                didRun(.failure(error))
            }
        }
    }
}

/// What a line typed in the command panel means.
enum TypedCommand: Equatable {
    case nothing
    case stop
    case send(text: String, words: Int)

    init(_ line: String) {
        var steerer = IncrementalWordSteerer(stride: 3)
        guard case .finalize(let full, _, let words, _) = steerer.onFinal(line) else {
            self = .nothing
            return
        }
        self = classifySpeechSignal(full) == .stop ? .stop : .send(text: full, words: words)
    }
}
