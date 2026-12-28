import EvaCore
import Foundation

/// A pooled HTTP client with a deadline for the whole request, including the streamed reply.
final class HTTPClient: Sendable {
    private let session: URLSession
    private let connectTimeout: Duration?

    init(timeout: TimeInterval, connectTimeout: Duration? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpMaximumConnectionsPerHost = 4
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
        self.connectTimeout = connectTimeout
    }

    deinit { session.finishTasksAndInvalidate() }

    /// Sends `body` as JSON with POST, or a GET without one. Errors never contain header values.
    func send(_ url: String, headers: [String: String], body: JSONValue? = nil) async throws -> HTTPReply {
        guard let target = URL(string: url), let scheme = target.scheme?.lowercased(),
              ["http", "https"].contains(scheme), target.host() != nil
        else { throw EvaError("builder error for url (\(url)): invalid URL") }
        var request = URLRequest(url: target)
        request.setValue("*/*", forHTTPHeaderField: "accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = Data(body.jsonString.utf8)
        }

        let watch = ConnectWatch()
        let limit = body == nil ? nil : connectTimeout
        let timer = Task {
            guard let limit else { return }
            if try await withTimeout(limit, { try await watch.connected.value() }) == nil { watch.expire() }
        }
        defer { timer.cancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: watch)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return HTTPReply(status: http.statusCode, contentType: http.value(forHTTPHeaderField: "content-type") ?? "",
                             bytes: bytes)
        } catch {
            try rethrowIfCancelled(error)
            let reason = watch.expired.load()
                ? "client error (Connect): operation timed out" : transportReason(error)
            throw EvaError("error sending request for url (\(url)): \(reason)")
        }
    }
}

/// Cancels a request that has not reached the server in time. `URLSession` has no connect timeout.
private final class ConnectWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let connected = Promise<Bool>()
    let expired = AtomicFlag()
    private let task = Locked<URLSessionTask?>(nil)

    func expire() {
        expired.store(true)
        task.with { $0 }?.cancel()
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { self.task.with { $0 = task } }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) { connected.resolve(.success(true)) }
}

/// Uses the wording that `diagnoseProviderError` looks for.
private func transportReason(_ error: Error) -> String {
    switch (error as? URLError)?.code {
    case .timedOut?: "operation timed out"
    case .cannotFindHost?, .dnsLookupFailed?:
        "client error (Connect): dns error: failed to lookup address information"
    case .cannotConnectToHost?: "client error (Connect): tcp connect error: \(error.localizedDescription)"
    case .networkConnectionLost?: "connection closed before message completed"
    default: error.localizedDescription
    }
}

struct HTTPReply: Sendable {
    let status: Int
    let contentType: String
    fileprivate let bytes: URLSession.AsyncBytes

    var isSuccess: Bool { (200..<300).contains(status) }

    /// Calls `line` for every line of the body, without its line break.
    func forEachLine(_ line: (String) -> Void) async throws {
        // Keep raw bytes until a line is complete: a chunk can end inside a multi-byte character.
        var buffer: [UInt8] = []
        try await reading {
            for try await byte in bytes {
                if byte == 10 {
                    line(String(decoding: buffer, as: UTF8.self))
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    buffer.append(byte)
                }
            }
        }
        if !buffer.isEmpty { line(String(decoding: buffer, as: UTF8.self)) }
    }

    func body() async throws -> [UInt8] {
        var out: [UInt8] = []
        try await reading { for try await byte in bytes { out.append(byte) } }
        return out
    }

    func json() async throws -> JSONValue {
        guard let value = StrictJSON.parse(try await body()) else { throw EvaError("error decoding response body") }
        return value
    }

    /// At most `limit` bytes. A broken connection ends the text early.
    func text(limit: Int = .max) async throws -> String {
        var out: [UInt8] = []
        do {
            for try await byte in bytes {
                out.append(byte)
                if out.count >= limit { break }
            }
        } catch {
            try rethrowIfCancelled(error)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func reading(_ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            try rethrowIfCancelled(error)
            throw EvaError("error decoding response body: \(transportReason(error))")
        }
    }
}

/// The standard text of an HTTP status (`StatusCode::canonical_reason`).
func canonicalReason(_ status: Int) -> String {
    let reasons = [
        100: "Continue", 101: "Switching Protocols", 102: "Processing",
        300: "Multiple Choices", 301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified",
        305: "Use Proxy", 307: "Temporary Redirect", 308: "Permanent Redirect",
        400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 406: "Not Acceptable", 407: "Proxy Authentication Required",
        408: "Request Timeout", 409: "Conflict", 410: "Gone", 411: "Length Required", 412: "Precondition Failed",
        413: "Payload Too Large", 414: "URI Too Long", 415: "Unsupported Media Type", 416: "Range Not Satisfiable",
        417: "Expectation Failed", 418: "I'm a teapot", 421: "Misdirected Request", 422: "Unprocessable Entity",
        423: "Locked", 424: "Failed Dependency", 425: "Too Early", 426: "Upgrade Required",
        428: "Precondition Required", 429: "Too Many Requests", 431: "Request Header Fields Too Large",
        451: "Unavailable For Legal Reasons",
        500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
        504: "Gateway Timeout", 505: "HTTP Version Not Supported", 506: "Variant Also Negotiates",
        507: "Insufficient Storage", 508: "Loop Detected", 510: "Not Extended",
        511: "Network Authentication Required",
    ]
    return reasons[status] ?? "Error"
}
