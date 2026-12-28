import Foundation

public enum BroadcastError: Error, Equatable, Sendable {
    /// The receiver fell behind and this many of the oldest messages were dropped. It can keep receiving.
    case lagged(UInt64)
    /// The sender is gone and every buffered message was read.
    case closed
}

/// Sends every message to every receiver. Releasing the sender closes the receivers.
public final class BroadcastSender<Message: Sendable>: @unchecked Sendable {
    private struct Weak { weak var receiver: BroadcastReceiver<Message>? }
    private let lock = NSLock()
    private let capacity: Int
    private var receivers: [Weak] = []

    public init(capacity: Int) { self.capacity = max(1, capacity) }

    deinit { for r in receivers { r.receiver?.close() } }

    /// Receives messages sent from now on. Releasing the receiver unsubscribes it.
    public func subscribe() -> BroadcastReceiver<Message> {
        let receiver = BroadcastReceiver<Message>(capacity: capacity)
        lock.withLock { receivers.append(Weak(receiver: receiver)) }
        return receiver
    }

    /// Never blocks on slow receivers. Returns how many receivers got the message.
    @discardableResult
    public func send(_ message: Message) -> Int {
        lock.withLock {
            receivers.removeAll { $0.receiver == nil }
            for r in receivers { r.receiver?.push(message) }
            return receivers.count
        }
    }
}

public final class BroadcastReceiver<Message: Sendable>: @unchecked Sendable, AsyncSequence {
    public typealias Element = Message

    private let lock = NSLock()
    private let capacity: Int
    private var buffer: [Message] = []
    private var head = 0
    private var lagged: UInt64 = 0
    private var closed = false
    private var nextWaiter: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Message, Error>)] = []

    fileprivate init(capacity: Int) { self.capacity = capacity }

    fileprivate func push(_ message: Message) {
        lock.lock()
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.continuation.resume(returning: message)
            return
        }
        buffer.append(message)
        if buffer.count - head > capacity {
            head += 1
            lagged += 1
        }
        compact()
        lock.unlock()
    }

    fileprivate func close() {
        let waiting = lock.withLock {
            closed = true
            defer { waiters.removeAll() }
            return waiters
        }
        for w in waiting { w.continuation.resume(throwing: BroadcastError.closed) }
    }

    private func compact() {
        if head == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= capacity {
            buffer.removeFirst(head)
            head = 0
        }
    }

    /// Call with the lock held. `nil` when there is nothing to read yet.
    private func take() -> Result<Message, Error>? {
        if lagged > 0 {
            defer { lagged = 0 }
            return .failure(BroadcastError.lagged(lagged))
        }
        if head < buffer.count {
            let message = buffer[head]
            head += 1
            compact()
            return .success(message)
        }
        return closed ? .failure(BroadcastError.closed) : nil
    }

    /// `nil` when empty. Drain with `while let m = try? rx.tryRecv() { … }`.
    public func tryRecv() throws -> Message? { try lock.withLock { take() }?.get() }

    /// Waits for the next message. Throws `BroadcastError`, or `CancellationError` when the task is cancelled.
    public func recv() async throws -> Message {
        let id = lock.withLock { () -> UInt64 in
            nextWaiter += 1
            return nextWaiter
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready: Result<Message, Error>? = lock.withLock {
                    if let ready = take() { return ready }
                    // A cancel after this check waits for the lock and then finds the waiter.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters.append((id, continuation))
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter = lock.withLock {
                waiters.firstIndex { $0.id == id }.map { waiters.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Like `recv`, but skips over lag. `nil` when the sender is gone or the task is cancelled.
    public func next() async -> Message? {
        while true {
            do {
                return try await recv()
            } catch BroadcastError.lagged {
                continue
            } catch {
                return nil
            }
        }
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        let receiver: BroadcastReceiver
        public func next() async -> Message? { await receiver.next() }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(receiver: self) }
}

/// A boolean shared between threads (`Arc<AtomicBool>`).
public final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    public init(_ value: Bool = false) { self.value = value }
    public func load() -> Bool { lock.withLock { value } }
    public func store(_ new: Bool) { lock.withLock { value = new } }
}
