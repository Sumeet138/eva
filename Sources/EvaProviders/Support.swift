import EvaCore
import Foundation
import os

let log = Logger(subsystem: "Eva-Computer", category: "providers")

/// Shared state behind a lock (`Arc<Mutex<T>>`).
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func with<R>(_ body: (inout Value) throws -> R) rethrows -> R { try lock.withLock { try body(&value) } }
}

/// A result that is set once and can be awaited by any number of tasks.
final class Promise<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var nextWaiter: UInt64 = 0
    private var waiters: [UInt64: CheckedContinuation<T, Error>] = [:]

    /// Later results are ignored.
    func resolve(_ new: Result<T, Error>) {
        let waiting = lock.withLock { () -> [CheckedContinuation<T, Error>] in
            guard result == nil else { return [] }
            result = new
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for w in waiting { w.resume(with: new) }
    }

    /// Throws `CancellationError` as soon as the waiting task is cancelled.
    func value() async throws -> T {
        let id = lock.withLock { () -> UInt64 in
            nextWaiter += 1
            return nextWaiter
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready: Result<T, Error>? = lock.withLock {
                    if let result { return result }
                    // A cancel after this check waits for the lock and then finds the waiter.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters[id] = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }
}

/// A signal that only wakes those already waiting.
final class Notify: @unchecked Sendable {
    private let current = Locked(Promise<Void>())

    /// Resolves at the next `notifyWaiters`, even one that comes before the promise is awaited.
    func notified() -> Promise<Void> { current.with { $0 } }

    func notifyWaiters() {
        let old = current.with { promise in
            defer { promise = Promise() }
            return promise
        }
        old.resolve(.success(()))
    }
}

/// `nil` when `limit` passes first. The operation is cancelled then, and must react to that.
func withTimeout<T: Sendable>(
    _ limit: Duration, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T? {
    try await withThrowingTaskGroup(of: T?.self) { group in
        defer { group.cancelAll() }
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: limit)
            return nil
        }
        guard let first = try await group.next() else { return nil }
        return first
    }
}

/// Runs a step whose failure is handled by the caller. A cancelled task never counts as such a
/// failure, so no fallback may run.
func attempt<T>(_ operation: () async throws -> T) async throws -> Result<T, Error> {
    do {
        return .success(try await operation())
    } catch {
        try rethrowIfCancelled(error)
        return .failure(error)
    }
}

func rethrowIfCancelled(_ error: Error) throws {
    if error is CancellationError || Task.isCancelled { throw CancellationError() }
}

/// The full message of an error (`format!("{err:#}")`).
func errorText(_ error: Error) -> String {
    (error as? EvaError)?.message ?? error.localizedDescription
}

func withContext(_ context: String, _ error: Error) -> Error {
    error is CancellationError ? error : EvaError("\(context): \(errorText(error))")
}

extension ContinuousClock.Instant {
    var elapsedMs: UInt64 { UInt64(max(0, (ContinuousClock.now - self) / .milliseconds(1))) }
}

extension String {
    /// `trim_end_matches('/')`
    var trimmingEndSlashes: String { String(trimmingScalarsEnd { $0 == "/" }) }
    var isBlank: Bool { trimmed().isEmpty }
}

extension StringProtocol where SubSequence == Substring {
    /// `trim_start`
    func trimmedStart() -> Substring { trimmingScalarsStart { $0.properties.isWhitespace } }
}

/// Splits a byte stream into lines without `\n` or a `\r` before it.
struct LineBuffer {
    private var bytes: [UInt8] = []
    private var scanned = 0

    mutating func append(_ chunk: some Sequence<UInt8>, line: (String) -> Void) {
        bytes.append(contentsOf: chunk)
        var start = 0
        while let end = bytes[scanned...].firstIndex(of: 10) {
            line(Self.text(bytes[start..<end]))
            start = end + 1
            scanned = start
        }
        bytes.removeFirst(start)
        scanned = bytes.count
    }

    /// The last line when it had no line break.
    mutating func finish() -> String? {
        defer { self = LineBuffer() }
        return bytes.isEmpty ? nil : Self.text(bytes[...])
    }

    private static func text(_ line: ArraySlice<UInt8>) -> String {
        String(decoding: line.last == 13 ? line.dropLast() : line, as: UTF8.self)
    }
}

/// Collects the text and thoughts of one turn and passes each piece on as it arrives.
final class TurnCollector: Sendable {
    private struct State {
        var text = ""
        var thoughts = ""
        var open = true
    }
    private let state = Locked(State())
    private let onDelta: DeltaSink?

    init(_ onDelta: DeltaSink? = nil) { self.onDelta = onDelta }

    func push(_ delta: TurnDelta) {
        let accepted = state.with { s -> Bool in
            guard s.open else { return false }
            switch delta {
            case .thought(let t): s.thoughts += t
            case .text(let t): s.text += t
            }
            return true
        }
        if accepted { onDelta?(delta) }
    }

    /// Adds text without reporting it as a delta.
    func append(_ text: String) {
        state.with { if $0.open { $0.text += text } }
    }

    /// Ignores everything that arrives later.
    @discardableResult
    func finish() -> (text: String, thoughts: String) {
        state.with { s in
            s.open = false
            return (s.text, s.thoughts)
        }
    }
}

/// JSON-RPC requests that wait for their response.
final class PendingCalls: Sendable {
    private struct State {
        var calls: [UInt64: Promise<JSONValue>] = [:]
        var nextId: UInt64 = 1
        var closed: Error?
    }
    private let state = Locked(State())

    func nextId() -> UInt64 {
        state.with { s in
            defer { s.nextId += 1 }
            return s.nextId
        }
    }

    func add(_ id: UInt64) -> Promise<JSONValue> {
        let promise = Promise<JSONValue>()
        let closed = state.with { s -> Error? in
            if s.closed == nil { s.calls[id] = promise }
            return s.closed
        }
        if let closed { promise.resolve(.failure(closed)) }
        return promise
    }

    @discardableResult
    func remove(_ id: UInt64) -> Promise<JSONValue>? { state.with { $0.calls.removeValue(forKey: id) } }

    /// The process is gone: fails every request, also later ones.
    func close(_ error: Error) {
        let waiting = state.with { s in
            s.closed = error
            defer { s.calls.removeAll() }
            return Array(s.calls.values)
        }
        for promise in waiting { promise.resolve(.failure(error)) }
    }
}
