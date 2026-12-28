import EvaCore
import Foundation

/// A vendor CLI with piped input and output. It is killed when the last reference goes away.
final class ChildProcess: @unchecked Sendable {
    enum ExitStatus: Equatable, Sendable, CustomStringConvertible {
        case code(Int32)
        case signal(Int32)

        var description: String {
            switch self {
            case .code(let c): "exit status: \(c)"
            case .signal(let s): "signal: \(s)"
            }
        }
    }

    typealias LineHandler = @Sendable (String, ChildProcess) -> Void

    let exit = Promise<ExitStatus>()
    /// Resolves when the child has closed all its output.
    let outputEnd = Promise<Void>()

    private let process: Process
    private let input: PipeWriter?
    private let lines = DispatchQueue(label: "eva.child.output")
    private var readers: [DispatchSourceRead] = []
    private let gone = Locked(false)

    /// `env` of `nil` inherits this app's environment. Handlers run one at a time and in order.
    init(
        exe: URL, args: [String], env: [String: String]?, cwd: URL, stdin: Bool = true,
        onLine: @escaping LineHandler, onErrorLine: LineHandler? = nil,
        onEnd: @escaping @Sendable () -> Void = {}
    ) throws {
        process = spawnCliCommand(exe, args)
        process.currentDirectoryURL = cwd
        if let env { process.environment = env }

        var childEnds: [FileHandle] = []
        defer { for end in childEnds { try? end.close() } }
        func makePipe() throws -> (read: Int32, write: Int32) {
            var fds: [Int32] = [0, 0]
            guard pipe(&fds) == 0 else { throw EvaError(String(cString: strerror(errno))) }
            for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            return (fds[0], fds[1])
        }

        if stdin {
            let ends = try makePipe()
            input = PipeWriter(fd: ends.write)
            childEnds.append(FileHandle(fileDescriptor: ends.read))
            process.standardInput = childEnds.last
        } else {
            input = nil
            process.standardInput = FileHandle.nullDevice
        }

        var outputs: [(fd: Int32, handler: LineHandler)] = []
        var started = false
        defer { if !started { for output in outputs { close(output.fd) } } }
        let out = try makePipe()
        outputs.append((out.read, onLine))
        childEnds.append(FileHandle(fileDescriptor: out.write))
        process.standardOutput = childEnds.last
        if let onErrorLine {
            let err = try makePipe()
            outputs.append((err.read, onErrorLine))
            childEnds.append(FileHandle(fileDescriptor: err.write))
            process.standardError = childEnds.last
        } else {
            process.standardError = FileHandle.nullDevice
        }

        let exit = self.exit
        process.terminationHandler = { p in
            exit.resolve(.success(p.terminationReason == .exit ? .code(p.terminationStatus) : .signal(p.terminationStatus)))
        }
        try process.run()
        started = true

        let open = Locked(outputs.count)
        for output in outputs {
            readers.append(read(output.fd, output.handler) { [gone, outputEnd] in
                guard open.with({ $0 -= 1; return $0 == 0 }) else { return }
                gone.with { $0 = true }
                onEnd()
                outputEnd.resolve(.success(()))
            })
        }
        for reader in readers { reader.activate() }
    }

    deinit {
        kill()
        for reader in readers { reader.cancel() }
    }

    private func read(
        _ fd: Int32, _ handler: @escaping LineHandler, _ onEnd: @escaping @Sendable () -> Void
    ) -> DispatchSourceRead {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: lines)
        var buffer = LineBuffer()
        var chunk = [UInt8](repeating: 0, count: 65536)
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(chunk[..<n]) { handler($0, self) }
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                if let last = buffer.finish() { handler(last, self) }
                source?.cancel()
                onEnd()
            }
        }
        source.setCancelHandler { close(fd) }
        return source
    }

    /// False once the child exited, was killed or closed its output.
    var isAlive: Bool { !gone.with { $0 } && process.isRunning }

    /// Waits until the child has taken all of `text`.
    func write(_ text: String) async throws {
        guard let input else { return }
        try await input.write(text).value()
    }

    /// Like `write`, without waiting or reporting errors. Order is kept.
    func send(_ text: String) { _ = input?.write(text) }

    /// Closes the input after everything written so far.
    func closeInput() { input?.finish() }

    func kill() {
        gone.with { $0 = true }
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        input?.abort()
    }

    /// Kills the child and waits until it is gone.
    func shutdown() async {
        kill()
        _ = try? await exit.value()
    }
}

/// Writes to a pipe on its own queue, so a child that does not read never blocks a caller.
private final class PipeWriter: @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "eva.child.input")
    private let aborted = AtomicFlag()
    private var closed = false // only used on `queue`

    init(fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    deinit { if !closed { close(fd) } }

    func write(_ text: String) -> Promise<Void> {
        let done = Promise<Void>()
        queue.async { done.resolve(Result { try self.writeAll(Array(text.utf8)) }) }
        return done
    }

    func finish() { queue.async(execute: closeNow) }

    /// Also stops a write in progress.
    func abort() {
        aborted.store(true)
        finish()
    }

    private func closeNow() {
        guard !closed else { return }
        closed = true
        close(fd)
    }

    private func writeAll(_ bytes: [UInt8]) throws {
        var sent = 0
        while sent < bytes.count {
            guard !closed, !aborted.load() else { throw Self.error(EPIPE) }
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, bytes.count - sent) }
            if n >= 0 {
                sent += n
            } else if errno == EAGAIN {
                var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&ready, 1, 100)
            } else if errno != EINTR {
                throw Self.error(errno)
            }
        }
    }

    private static func error(_ code: Int32) -> EvaError {
        EvaError("\(String(cString: strerror(code))) (os error \(code))")
    }
}
