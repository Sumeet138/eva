import EvaCore
import Foundation

/// Out-of-process accessibility helper: a hung app can then never freeze the notch, hotkeys or `Esc`.

public let uiaHelperTimeout = Duration.milliseconds(1500)

public enum HelperRequest: Codable, Equatable, Sendable {
    case ping
    case snapshotForeground(maxNodes: Int)
    case snapshotWindow(hwnd: Int, maxNodes: Int)

    private enum CodingKeys: String, CodingKey {
        case op, hwnd
        case maxNodes = "max_nodes"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func maxNodes() throws -> Int { Int(try c.decode(UInt32.self, forKey: .maxNodes)) }
        switch try c.decode(String.self, forKey: .op) {
        case "ping": self = .ping
        case "snapshot_foreground": self = .snapshotForeground(maxNodes: try maxNodes())
        case "snapshot_window":
            self = .snapshotWindow(hwnd: try c.decode(Int.self, forKey: .hwnd), maxNodes: try maxNodes())
        case let op:
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "unknown variant `\(op)`")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ping: try c.encode("ping", forKey: .op)
        case .snapshotForeground(let maxNodes):
            try c.encode("snapshot_foreground", forKey: .op)
            try c.encode(maxNodes, forKey: .maxNodes)
        case .snapshotWindow(let hwnd, let maxNodes):
            try c.encode("snapshot_window", forKey: .op)
            try c.encode(hwnd, forKey: .hwnd)
            try c.encode(maxNodes, forKey: .maxNodes)
        }
    }
}

public enum HelperResponse: Codable, Equatable, Sendable {
    case pong
    case snapshot(UiSnapshot)
    case error(message: String)

    private enum CodingKeys: String, CodingKey { case status, snapshot, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "pong": self = .pong
        case "snapshot": self = .snapshot(try c.decode(UiSnapshot.self, forKey: .snapshot))
        case "error": self = .error(message: try c.decode(String.self, forKey: .message))
        case let status:
            throw DecodingError.dataCorruptedError(
                forKey: .status, in: c, debugDescription: "unknown variant `\(status)`")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pong: try c.encode("pong", forKey: .status)
        case .snapshot(let snapshot):
            try c.encode("snapshot", forKey: .status)
            try c.encode(snapshot, forKey: .snapshot)
        case .error(let message):
            try c.encode("error", forKey: .status)
            try c.encode(message, forKey: .message)
        }
    }
}

/// Entrypoint executed inside `eva uia-helper`: reads newline-delimited `HelperRequest`
/// JSON from stdin, performs isolated snapshots, and writes `HelperResponse` JSON to stdout.
public func runUiaHelperStdio() async throws {
    let engine = UiaEngine.start()
    ignoreBrokenPipe(STDOUT_FILENO)
    while let line = readLine() {
        if line.trimmed().isEmpty { continue }
        let response = await respond(to: line, engine)
        try writeLine(response, to: .standardOutput)
    }
}

func respond(to line: String, _ engine: UiaEngine) async -> HelperResponse {
    let request: HelperRequest
    do {
        request = try JSONDecoder().decode(HelperRequest.self, from: Data(line.utf8))
    } catch {
        return .error(message: "invalid helper request: \(error)")
    }
    do {
        switch request {
        case .ping: return .pong
        case .snapshotForeground(let maxNodes):
            return .snapshot(try await engine.snapshotForeground(maxNodes: maxNodes))
        case .snapshotWindow(let hwnd, let maxNodes):
            return .snapshot(try await engine.snapshotWindow(hwnd: hwnd, maxNodes: maxNodes))
        }
    } catch {
        return .error(message: "\(error)")
    }
}

/// Writing to a closed pipe then throws instead of killing the process.
private func ignoreBrokenPipe(_ fd: Int32) { _ = fcntl(fd, F_SETNOSIGPIPE, 1) }

private func writeLine(_ message: some Encodable, to file: FileHandle) throws {
    try file.write(contentsOf: Data((JSONValue(encoding: message).jsonString + "\n").utf8))
}

/// Parent-side supervisor managing a single `eva uia-helper` child, killed when this is released.
/// `request` blocks until the helper answers. Use from one thread at a time.
public final class SupervisedUiaHelper {
    private let child = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private var buffer = Data()

    private init(_ exe: URL) throws {
        child.executableURL = exe
        child.arguments = ["uia-helper"]
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        ignoreBrokenPipe(stdin.fileHandleForWriting.fileDescriptor)
        do {
            try child.run()
        } catch {
            throw EvaError("Failed to spawn UIA helper \(exe.path): \(error.localizedDescription)")
        }
    }

    public static func spawn(_ exe: URL) throws -> SupervisedUiaHelper { try SupervisedUiaHelper(exe) }

    deinit {
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
    }

    public func request(_ req: HelperRequest) throws -> HelperResponse {
        try writeLine(req, to: stdin.fileHandleForWriting)
        let line = try readReply()
        do {
            return try JSONDecoder().decode(HelperResponse.self, from: line)
        } catch {
            throw EvaError("Malformed UIA helper JSON response: \(error)")
        }
    }

    private func readReply() throws -> Data {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            if let end = buffer.firstIndex(of: 10) {
                defer { buffer = Data(buffer[(end + 1)...]) }
                return Data(buffer[..<end])
            }
            let n = read(stdout.fileHandleForReading.fileDescriptor, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw EvaError("UIA helper closed stdout unexpectedly") }
            buffer.append(contentsOf: chunk[..<n])
        }
    }
}
