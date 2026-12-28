// Waits for the model, a tool, the user and Stop at once.
// The work runs in its own task, and the run loop sleeps until something rings its bell. It then looks at
// each source in a fixed order. Events are only ever taken from the receiver by the loop itself, so an event that
// arrives while something else wins is still there for the next look, or for the caller after the run.

import EvaCore
import Foundation

/// A value shared between threads (`Arc<RwLock<T>>`).
final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    @discardableResult
    func with<T>(_ body: (inout Value) throws -> T) rethrows -> T { try lock.withLock { try body(&value) } }
}

/// Wakes the run loop. Rings while the loop is busy are kept as one.
final class Bell: @unchecked Sendable {
    private let continuation: AsyncStream<Void>.Continuation
    /// Only the run loop uses it.
    private var rings: AsyncStream<Void>.Iterator
    private var listeners: [Task<Void, Never>] = []

    /// Rings for every message of `hub` and whenever speech begins or ends. Stop sends one too, after it sets the cancel flag.
    init(_ hub: SteeringHub) {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.continuation = continuation
        rings = stream.makeAsyncIterator()
        let messages = hub.subscribe(), speech = hub.subscribeToSpeech()
        listeners = [
            Task { while await messages.next() != nil { continuation.yield() } },
            Task { while await speech.next() != nil { continuation.yield() } },
        ]
    }

    deinit { listeners.forEach { $0.cancel() } }

    func ring() { continuation.yield() }

    /// Returns at the next ring, or when the calling task is cancelled.
    func wait() async { await rings.next() }

    /// Runs `work` in its own task and rings when it ends.
    func start<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) -> Job<T> { Job(self, work) }

    func ring(after delay: Duration) -> Task<Void, Never> {
        Task { [self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            ring()
        }
    }
}

/// Work that the run loop watches.
final class Job<T: Sendable>: Sendable {
    private let outcome = Shared<Result<T, Error>?>(nil)
    private let task: Task<Void, Never>

    fileprivate init(_ bell: Bell, _ work: @escaping @Sendable () async throws -> T) {
        task = Task { [outcome] in
            let result: Result<T, Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            outcome.with { $0 = result }
            bell.ring()
        }
    }

    /// `nil` while the work is running.
    var result: Result<T, Error>? { outcome.with { $0 } }

    func cancel() { task.cancel() }
}
