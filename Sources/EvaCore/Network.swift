import Foundation

private let degradedRttMs: UInt64 = 350
private let severeJitterMs: UInt64 = 280
private let probeTimeoutMs: UInt64 = 1400
private let fallbackProbeTimeoutMs: UInt64 = 2500
private let maxRttHistory = 8

/// Standard HTTPS hostnames used only when raw DNS-over-HTTPS IPs (`1.1.1.1:443`, `8.8.8.8:443`)
/// are blocked by an ISP, firewall, VPN, or IPv6-only/NAT64 network.
private let defaultFallbackHosts = ["connectivitycheck.gstatic.com:443", "github.com:443"]

public enum NetworkStatus: Equatable, Sendable {
    case unknown
    case healthy(rttMs: UInt64)
    case degraded(rttMs: UInt64, lossPct: UInt8, detail: String)
    case offline(detail: String)
}

/// JSON form: `"unknown"` or `{"healthy": {"rtt_ms": 24}}`.
extension NetworkStatus: Codable {
    private enum Kind: String, CodingKey { case healthy, degraded, offline }
    private enum Field: String, CodingKey {
        case rttMs = "rtt_ms"
        case lossPct = "loss_pct"
        case detail
    }

    public init(from decoder: Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            guard name == "unknown" else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "unknown network status \(name)"))
            }
            self = .unknown
            return
        }
        let c = try decoder.container(keyedBy: Kind.self)
        guard let kind = c.allKeys.first else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "unknown network status"))
        }
        let f = try c.nestedContainer(keyedBy: Field.self, forKey: kind)
        switch kind {
        case .healthy:
            self = .healthy(rttMs: try f.decode(UInt64.self, forKey: .rttMs))
        case .degraded:
            self = .degraded(
                rttMs: try f.decode(UInt64.self, forKey: .rttMs),
                lossPct: try f.decode(UInt8.self, forKey: .lossPct),
                detail: try f.decode(String.self, forKey: .detail))
        case .offline:
            self = .offline(detail: try f.decode(String.self, forKey: .detail))
        }
    }

    public func encode(to encoder: Encoder) throws {
        if self == .unknown {
            var c = encoder.singleValueContainer()
            try c.encode("unknown")
            return
        }
        var c = encoder.container(keyedBy: Kind.self)
        switch self {
        case .unknown: break
        case .healthy(let rttMs):
            var f = c.nestedContainer(keyedBy: Field.self, forKey: .healthy)
            try f.encode(rttMs, forKey: .rttMs)
        case .degraded(let rttMs, let lossPct, let detail):
            var f = c.nestedContainer(keyedBy: Field.self, forKey: .degraded)
            try f.encode(rttMs, forKey: .rttMs)
            try f.encode(lossPct, forKey: .lossPct)
            try f.encode(detail, forKey: .detail)
        case .offline(let detail):
            var f = c.nestedContainer(keyedBy: Field.self, forKey: .offline)
            try f.encode(detail, forKey: .detail)
        }
    }
}

public struct NetworkSnapshot: Equatable, Sendable {
    public var status: NetworkStatus
    public var checkedAt: SuspendingClock.Instant?
    public var consecutiveFailures: UInt32
    public var recentRttsMs: [UInt64]

    public init(
        status: NetworkStatus = .unknown, checkedAt: SuspendingClock.Instant? = nil, consecutiveFailures: UInt32 = 0,
        recentRttsMs: [UInt64] = []
    ) {
        self.status = status
        self.checkedAt = checkedAt
        self.consecutiveFailures = consecutiveFailures
        self.recentRttsMs = recentRttsMs
    }

    public var isOffline: Bool { if case .offline = status { true } else { false } }
    public var isDegraded: Bool { if case .degraded = status { true } else { false } }
    public var isHealthy: Bool { if case .healthy = status { true } else { false } }

    public var rttMs: UInt64? {
        switch status {
        case .healthy(let rtt), .degraded(let rtt, _, _): rtt
        default: nil
        }
    }

    /// Compact badge for the Dynamic Notch & Companion header (`nil` when healthy).
    public var notchBadge: String? {
        switch status {
        case .offline: "No internet"
        case .degraded(let rtt, let loss, _): "\(loss > 0 ? "Unstable" : "Slow") internet · \(rtt)ms"
        default: nil
        }
    }

    /// Actionable prompt shown in the app when internet health degrades or drops.
    public var userPrompt: String? {
        switch status {
        case .offline:
            "No internet connection detected. Reconnect Wi-Fi/Ethernet — local controls and Stop still work."
        case .degraded(let rtt, let loss, let detail):
            "Internet looks weak (~\(rtt)ms\(loss > 0 ? ", \(loss)% probe loss" : "")). Cloud model steps may stall — \(detail)."
        default: nil
        }
    }
}

public enum FailureDiagnosis: String, Codable, Sendable {
    case offline
    case weakInternet = "weak_internet"
    case providerSlow = "provider_slow"
    case providerTimeout = "provider_timeout"
    case quotaExceeded = "quota_exceeded"
    case authRequired = "auth_required"
    case invalidModel = "invalid_model"
    case transportError = "transport_error"
}

/// Classifies a live slow-turn wait (>5s) without falsely blaming Wi-Fi when the internet is fast!
public func diagnoseSlowTurn(elapsedMs: UInt64, modelLabel: String, net: NetworkSnapshot) -> String {
    let secs = max(elapsedMs / 1000, 1)
    return switch net.status {
    case .offline: "No internet connection · waiting for reconnect or click Stop"
    case .degraded(let rtt, _, _): "Weak internet (\(rtt)ms) · \(modelLabel) delayed (\(secs)s)"
    case .healthy(let rtt): "Waiting on \(modelLabel) (\(secs)s · internet ok \(rtt)ms)"
    case .unknown: "Waiting for \(modelLabel) · over \(secs) seconds"
    }
}

private let authErrors = [
    "unauthorized",
    "sign in",
    "not authenticated",
    "401",
    "invalid api key",
    "invalid_api_key",
    "api key not valid",
    "api_key_invalid",
    "api key is empty",
    "invalid x-api-key",
    "incorrect api key",
    "authentication failed",
    "authentication_error",
    "token expired",
]

private let modelErrors = [
    "model not found",
    "unknown model",
    "invalid model",
    "unsupported model",
    "does not exist",
    "no model selected",
]

private let transportErrors = [
    "network is unreachable",
    "connection refused",
    "connection reset",
    "dns error",
    "failed to connect",
    "error sending request",
    "no such host",
    "internet disconnected",
    "network error",
    "broken pipe",
    "unexpected eof",
    "server error (503",
    "server error (502",
    "server error (504",
    "http 503",
    "http 502",
    "http 504",
    "503 unavailable",
    "503 service unavailable",
    "502 bad gateway",
    "504 gateway timeout",
    "connection closed before message completed",
    "error trying to connect",
    "failed to lookup address",
]

private let quotaErrors = [
    "quota reached",
    "quota exceeded",
    "quota exhausted",
    "insufficient_quota",
    "usage limit reached",
    "hit your usage limit",
    "exceeded your current quota",
    "credit balance is too low",
    "insufficient credits",
    "out of credits",
    "billing hard limit",
]

private let rateErrors = [
    "rate limit reached",
    "rate limit exceeded",
    "rate_limit_exceeded",
    "too many requests",
    "http 429",
    "resource_exhausted",
]

/// Distinguishes quota, auth, invalid model, offline internet, weak internet, provider timeout,
/// and endpoint transport errors so users always get an accurate recovery message.
public func diagnoseProviderError(
    _ raw: String, modelLabel: String, providerName: String, net: NetworkSnapshot
) -> (FailureDiagnosis, String) {
    if raw.startsWith("OpenCode free-tier model ") { return (.quotaExceeded, raw) }
    if let quota = detectQuotaOrRateLimit(raw, provider: providerName) { return (.quotaExceeded, quota) }

    let low = raw.asciiLowercased()
    if authErrors.contains(where: { low.containsText($0) }) {
        return (.authRequired, "Sign in again or update credentials for \(modelLabel) in Settings.")
    }
    if modelErrors.contains(where: { low.containsText($0) }) {
        return (.invalidModel, "\(modelLabel) is unavailable. Choose a working model in Settings.")
    }

    let isTimeout = low.containsText("timeout") || low.containsText("timed out")
    if isTimeout || transportErrors.contains(where: { low.containsText($0) }) {
        switch net.status {
        case .offline:
            return (.offline, "No internet connection. Check Wi-Fi or Ethernet and retry.")
        case .degraded(let rtt, _, _):
            return (
                .weakInternet,
                "Weak internet connection (~\(rtt)ms) interrupted \(modelLabel). Check Wi-Fi and retry."
            )
        case .healthy(let rtt) where isTimeout:
            return (
                .providerTimeout,
                "\(modelLabel) timed out (internet is healthy at \(rtt)ms). Retry or switch models in Settings."
            )
        case .healthy(let rtt):
            return (
                .transportError,
                "Network error reaching \(providerName) (internet is healthy at \(rtt)ms). Check endpoint or retry."
            )
        case .unknown where isTimeout:
            return (
                .providerTimeout,
                "Model took too long. Check your connection or choose another model in Settings."
            )
        case .unknown:
            return (.transportError, "Network connection weak or unavailable. Check your internet and retry.")
        }
    }
    return (.invalidModel, "\(modelLabel) unavailable. Choose a working model in Settings.")
}

public func detectQuotaOrRateLimit(_ raw: String, provider: String) -> String? {
    let lower = raw.asciiLowercased()
    let label: String
    if quotaErrors.contains(where: { lower.containsText($0) }) {
        label = "quota reached"
    } else if rateErrors.contains(where: { lower.containsText($0) }) {
        label = "rate limited"
    } else {
        return nil
    }
    if let after = lower.splitOnce("resets in ")?.1, let word = after.splitWhitespace().first {
        let delay = word.trimmingScalarsEnd { $0 == "." || $0 == "," || $0 == "\"" }
        let isDigit = { (b: UInt8) in b >= 48 && b <= 57 }
        let isUnit = { (b: UInt8) in "smhd".utf8.contains(b) }
        if delay.utf8.count <= 24, let first = delay.utf8.first, let last = delay.utf8.last,
           isDigit(first), isUnit(last), delay.utf8.allSatisfy({ isDigit($0) || isUnit($0) }) {
            return "\(provider) \(label). Resets in \(delay). Switch providers or retry later."
        }
    }
    return "\(provider) \(label). Switch providers or retry later."
}

/// A numeric IP address and port.
public struct SocketAddr: Hashable, Sendable, CustomStringConvertible {
    public var ip: String
    public var port: UInt16

    public init(ip: String, port: UInt16) {
        self.ip = ip
        self.port = port
    }

    public var description: String { ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)" }
}

/// Low-overhead network health monitor.
/// Never spins when idle; probes on demand (or on slow turns / transport errors) using fast TCP
/// connects to public anycast endpoints to separate local Wi-Fi issues from slow cloud providers.
public final class NetworkMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var current = NetworkSnapshot()
    private let endpoints: [SocketAddr]
    private let fallbackHosts: [String]
    private let minProbeInterval: Duration = .seconds(4)

    public convenience init() {
        self.init(
            endpoints: [SocketAddr(ip: "1.1.1.1", port: 443), SocketAddr(ip: "8.8.8.8", port: 443)],
            fallbackHosts: defaultFallbackHosts)
    }

    /// `fallbackHosts` are `host:port` strings, tried only when every endpoint fails.
    public init(endpoints: [SocketAddr], fallbackHosts: [String] = []) {
        self.endpoints = endpoints
        self.fallbackHosts = fallbackHosts
    }

    public func snapshot() -> NetworkSnapshot { lock.withLock { current } }

    public func setSnapshot(_ snapshot: NetworkSnapshot) { lock.withLock { current = snapshot } }

    /// Returns the cached result while it is fresh, or runs a fast concurrent TCP probe.
    @discardableResult
    public func probe(force: Bool) async -> NetworkSnapshot {
        let cached = snapshot()
        if !force, let checked = cached.checkedAt, checked.duration(to: .now) < minProbeInterval { return cached }

        let rtts = await Self.collect(endpoints) { address in
            await Self.probeTcp(Self.numericAddress(address), timeoutMs: probeTimeoutMs)
        }
        if rtts.isEmpty && !fallbackHosts.isEmpty {
            let fallback = await Self.collect(fallbackHosts) { await Self.probeHost($0) }
            if !fallback.isEmpty { return applyProbeOutcome(fallback, totalProbes: fallbackHosts.count) }
        }
        return applyProbeOutcome(rtts, totalProbes: max(endpoints.count, 1))
    }

    /// Pure deterministic classification used by both live probes and tests.
    @discardableResult
    public func applyProbeOutcome(_ okRtts: [UInt64], totalProbes: Int) -> NetworkSnapshot {
        lock.withLock {
            current.checkedAt = .now
            guard let best = okRtts.min() else {
                if current.consecutiveFailures < .max { current.consecutiveFailures += 1 }
                current.status = .offline(detail: "all connectivity probes timed out or failed")
                return current
            }
            current.consecutiveFailures = 0
            current.recentRttsMs = (current.recentRttsMs + [best]).suffix(maxRttHistory)

            let failed = max(totalProbes - okRtts.count, 0)
            let loss = UInt8(failed * 100 / max(totalProbes, 1))
            let jitter = current.recentRttsMs.max()! - current.recentRttsMs.min()!

            if best >= degradedRttMs || loss > 0 || jitter >= severeJitterMs {
                let detail = loss > 0 ? "packet loss detected"
                    : best >= degradedRttMs ? "high latency" : "unstable latency (jitter \(jitter)ms)"
                current.status = .degraded(rttMs: best, lossPct: loss, detail: detail)
            } else {
                current.status = .healthy(rttMs: best)
            }
            return current
        }
    }

    // MARK: Probes

    private static func collect<T: Sendable>(
        _ items: [T], _ probe: @escaping @Sendable (T) async -> UInt64?
    ) async -> [UInt64] {
        await withTaskGroup(of: UInt64?.self) { group in
            for item in items { group.addTask { await probe(item) } }
            var ok: [UInt64] = []
            for await rtt in group { if let rtt { ok.append(rtt) } }
            return ok
        }
    }

    /// A raw `sockaddr`.
    private typealias Address = Data

    /// Runs blocking calls off the cooperative pool and returns the first non-nil result,
    /// or `nil` when all of them fail or the timeout passes. Late results are ignored.
    private static func race<T: Sendable>(
        timeoutMs: UInt64, _ jobs: [@Sendable () -> T?]
    ) async -> T? {
        guard !jobs.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            let once = FirstResult(jobs.count, continuation)
            let queue = DispatchQueue.global(qos: .userInitiated)
            for job in jobs { queue.async { once.finish(job()) } }
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(timeoutMs))) { once.finish(nil, giveUp: true) }
        }
    }

    private static func probeTcp(_ address: Address?, timeoutMs: UInt64) async -> UInt64? {
        guard let address else { return nil }
        return await race(timeoutMs: timeoutMs, [{ connectRtt(address, timeoutMs: timeoutMs) }])
    }

    /// Resolves `host` and connects to at most one IPv4 and one IPv6 address concurrently so a
    /// broken address family does not starve the working one.
    private static func probeHost(_ host: String) async -> UInt64? {
        let start = DispatchTime.now().uptimeNanoseconds
        guard let resolved = await race(timeoutMs: fallbackProbeTimeoutMs, [{ @Sendable in resolve(host) }]) else { return nil }
        let spent = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        guard spent < fallbackProbeTimeoutMs else { return nil }
        let remaining = fallbackProbeTimeoutMs - spent
        return await race(
            timeoutMs: remaining, resolved.map { address in { connectRtt(address, timeoutMs: remaining) } })
    }

    private static func numericAddress(_ address: SocketAddr) -> Address? {
        lookup(address.ip, String(address.port), flags: AI_NUMERICHOST | AI_NUMERICSERV)?.first
    }

    /// The first IPv4 and the first IPv6 address of a `host:port` string. Blocks.
    private static func resolve(_ hostPort: String) -> [Address]? {
        guard let colon = hostPort.lastIndex(of: ":") else { return nil }
        let host = hostPort[..<colon].trimmingScalars { $0 == "[" || $0 == "]" }
        guard let all = lookup(String(host), String(hostPort[hostPort.index(after: colon)...]), flags: AI_NUMERICSERV)
        else { return nil }
        let family = { (a: Address) in a.withUnsafeBytes { $0.loadUnaligned(as: sockaddr.self).sa_family } }
        let picked = [AF_INET, AF_INET6].compactMap { wanted in all.first { family($0) == sa_family_t(wanted) } }
        return picked.isEmpty ? nil : picked
    }

    private static func lookup(_ host: String, _ port: String, flags: Int32) -> [Address]? {
        var hints = addrinfo()
        hints.ai_flags = flags
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, port, &hints, &list) == 0 else { return nil }
        defer { freeaddrinfo(list) }
        return sequence(first: list, next: { $0?.pointee.ai_next }).compactMap { node in
            node.map { Data(bytes: $0.pointee.ai_addr, count: Int($0.pointee.ai_addrlen)) }
        }
    }

    /// Milliseconds to complete a TCP handshake. Blocks for at most `timeoutMs`.
    private static func connectRtt(_ address: Address, timeoutMs: UInt64) -> UInt64? {
        let start = DispatchTime.now().uptimeNanoseconds
        let elapsed = { (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        return address.withUnsafeBytes { raw -> UInt64? in
            let addr = raw.bindMemory(to: sockaddr.self).baseAddress!
            let fd = socket(Int32(addr.pointee.sa_family), SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            if connect(fd, addr, socklen_t(raw.count)) == 0 { return elapsed() }
            guard errno == EINPROGRESS || errno == EINTR else { return nil }
            while true {
                let spent = elapsed()
                guard spent < timeoutMs else { return nil }
                var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let n = poll(&p, 1, Int32(timeoutMs - spent))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return nil }
                var failure: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &size) == 0, failure == 0 else { return nil }
                return elapsed()
            }
        }
    }
}

/// Resumes once: with the first value, or `nil` when all jobs failed or the time is up.
private final class FirstResult<T: Sendable>: @unchecked Sendable {
    let lock = NSLock()
    var pending: Int
    var continuation: CheckedContinuation<T?, Never>?
    init(_ pending: Int, _ continuation: CheckedContinuation<T?, Never>) {
        self.pending = pending
        self.continuation = continuation
    }
    func finish(_ value: T?, giveUp: Bool = false) {
        let ready = lock.withLock { () -> CheckedContinuation<T?, Never>? in
            pending -= 1
            guard value != nil || giveUp || pending == 0 else { return nil }
            defer { continuation = nil }
            return continuation
        }
        ready?.resume(returning: value)
    }
}
