import EvaCore
import Foundation
import Testing
@testable import EvaProviders

func tempDir(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID().hyphenated)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func writeExecutable(_ file: URL, _ text: String) throws {
    try Data(text.utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
}

/// Writes a Python script and something that starts it like a vendor CLI.
func pythonCli(_ dir: URL, _ source: String) throws -> URL {
    let script = dir.appending(path: "mock.py")
    try Data(source.utf8).write(to: script)
    let shim = dir.appending(path: "mock.sh")
    try writeExecutable(shim, "#!/bin/sh\nexec python3 \"\(script.path)\" \"$@\"\n")
    return shim
}

func turn(
    _ prompt: String, system: String = "", images: [ChatImage] = [], model: String, effort: ReasoningEffort = .low,
    new: Bool = true
) -> TurnRequest {
    TurnRequest(systemPrompt: system, prompt: prompt, images: images, model: model, effort: effort, newSession: new)
}

/// The deltas of a turn, readable from any thread.
final class Deltas: Sendable {
    private let list = Locked<[TurnDelta]>([])
    let first = Promise<Void>()
    var all: [TurnDelta] { list.with { $0 } }
    var sink: DeltaSink {
        { delta in
            self.list.with { $0.append(delta) }
            self.first.resolve(.success(()))
        }
    }
}

func expectError(_ body: () async throws -> some Any) async -> String {
    do {
        _ = try await body()
        Issue.record("expected an error")
        return ""
    } catch {
        return "\(errorText(error)) \(error)"
    }
}

/// True once the process no longer exists.
func waitUntilGone(_ pid: Int32) async throws -> Bool {
    for _ in 0..<100 {
        if kill(pid, 0) != 0 { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return false
}

/// A loopback HTTP server that answers one connection per response, then stops listening.
final class MockHTTP: @unchecked Sendable {
    let base: String
    private let captured = Promise<[String]>()

    static func ok(_ contentType: String, _ body: String) -> [UInt8] { reply("200 OK", contentType, body) }

    static func reply(_ status: String, _ contentType: String, _ body: String) -> [UInt8] {
        Array("HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
    }

    init(_ responses: [[UInt8]], delay: TimeInterval = 0) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                bind(listener, a, size) == 0 && listen(listener, 8) == 0 && getsockname(listener, a, &size) == 0
            }
        }
        guard bound else { throw EvaError("could not start the mock server") }
        base = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
        let captured = captured
        Thread.detachNewThread {
            var requests: [String] = []
            for response in responses {
                let sock = accept(listener, nil, nil)
                var on: Int32 = 1
                setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                requests.append(Self.readRequest(sock))
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                var sent = 0
                while sent < response.count {
                    let n = response.withUnsafeBytes { write(sock, $0.baseAddress! + sent, response.count - sent) }
                    if n <= 0 { break }
                    sent += n
                }
                shutdown(sock, SHUT_WR)
                // Closing with unread request bytes could reset the connection.
                var rest = [UInt8](repeating: 0, count: 4096)
                while read(sock, &rest, rest.count) > 0 {}
                close(sock)
            }
            close(listener)
            captured.resolve(.success(requests))
        }
    }

    func requests() async throws -> [String] { try await captured.value() }

    private static func readRequest(_ sock: Int32) -> String {
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(sock, &chunk, chunk.count)
            if n <= 0 { break }
            bytes += chunk[..<n]
            let text = String(decoding: bytes, as: UTF8.self)
            guard let (head, body) = text.splitOnce("\r\n\r\n") else { continue }
            let length = head.textLines().compactMap { line -> Int? in
                guard let (name, value) = line.splitOnce(":"), name.equalsIgnoringASCIICase("content-length") else { return nil }
                return Int(value.trimmed())
            }.first ?? 0
            if body.utf8.count >= length { break }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
