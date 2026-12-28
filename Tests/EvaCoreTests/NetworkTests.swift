import Foundation
import Testing
@testable import EvaCore

/// A TCP listener on a free loopback port. The kernel completes handshakes without an `accept`.
private final class LoopbackListener {
    let address: SocketAddr
    private let fd: Int32

    init() throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = fd
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        address = SocketAddr(ip: "127.0.0.1", port: UInt16(bigEndian: addr.sin_port))
        try #require(ok)
    }

    deinit { close(fd) }

    /// An address nothing listens on.
    static func closedAddress() throws -> SocketAddr { try LoopbackListener().address }
}

@Suite struct NetworkTests {
    @Test func distinguishesHealthyDegradedAndOfflineNetworks() throws {
        let mon = NetworkMonitor()

        let healthy = mon.applyProbeOutcome([24, 31], totalProbes: 2)
        #expect(healthy.isHealthy)
        #expect(healthy.rttMs == 24)
        #expect(healthy.notchBadge == nil)

        let slow = diagnoseSlowTurn(elapsedMs: 7200, modelLabel: "Gemini Helium", net: healthy)
        #expect(slow.contains("internet ok 24ms"))
        #expect(!slow.contains("Weak internet"))

        let degraded = mon.applyProbeOutcome([480], totalProbes: 2)
        #expect(degraded.isDegraded)
        #expect(try #require(degraded.notchBadge).contains("480ms"))
        let weak = diagnoseSlowTurn(elapsedMs: 6500, modelLabel: "Gemini Helium", net: degraded)
        #expect(weak.contains("Weak internet (480ms)"))

        let offline = mon.applyProbeOutcome([], totalProbes: 2)
        #expect(offline.isOffline)
        #expect(offline.notchBadge == "No internet")
        #expect(try #require(offline.userPrompt).contains("local controls"))
    }

    @Test func providerErrorDiagnosisSeparatesQuotaAuthOfflineAndProviderTimeout() {
        let healthy = NetworkSnapshot(status: .healthy(rttMs: 28))
        let offline = NetworkSnapshot(status: .offline(detail: "down"))
        let degraded = NetworkSnapshot(status: .degraded(rttMs: 520, lossPct: 50, detail: "packet loss"))

        func check(
            _ raw: String, _ model: String, _ provider: String, _ net: NetworkSnapshot,
            _ kind: FailureDiagnosis, _ text: String = "", line: SourceLocation = #_sourceLocation
        ) {
            let (found, msg) = diagnoseProviderError(raw, modelLabel: model, providerName: provider, net: net)
            #expect(found == kind, sourceLocation: line)
            #expect(text.isEmpty || msg.contains(text), "\(msg)", sourceLocation: line)
        }

        // Quota never blames Wi-Fi even if offline
        check("Quota reached. Resets in 20m.", "Gemini Helium", "Antigravity", offline, .quotaExceeded, "Resets in 20m")
        // Timeout with healthy internet blames provider, NOT internet
        check("request timed out", "Gemini Helium", "Antigravity", healthy, .providerTimeout, "internet is healthy at 28ms")
        // Timeout with weak internet warns about weak internet
        check("request timed out", "Gemini Helium", "Antigravity", degraded, .weakInternet, "520ms")
        // Transport failure when offline clearly reports No internet
        check("connection refused", "Gemini Helium", "Antigravity", offline, .offline, "No internet")
        // Auth failure directs user to Settings
        check("HTTP 401 unauthorized", "Codex", "Codex", healthy, .authRequired, "Settings")
        // OpenAI 429 insufficient_quota reports quota reached, not generic rate limiting
        check(
            "HTTP 429 Too Many Requests: insufficient_quota: You exceeded your current quota",
            "gpt-5-mini", "OpenAI", healthy, .quotaExceeded, "quota reached")
        // Anthropic HTTP 400 low credit balance reports quota reached, not invalid model
        check(
            "HTTP 400 Bad Request: invalid_request_error: Your credit balance is too low to access the Anthropic API.",
            "claude-sonnet-4-6", "Anthropic", healthy, .quotaExceeded, "quota reached")
        // Gemini HTTP 400 invalid API key reports auth required, not invalid model
        check(
            "HTTP 400 Bad Request: INVALID_ARGUMENT: API key not valid. Please pass a valid API key.",
            "gemini-2.5-flash", "Gemini", healthy, .authRequired, "Settings")
        // Gateway 503 with custom wording still diagnoses as transport/offline
        check("HTTP 503 Service Unavailable: upstream overloaded", "gpt-5-mini", "OpenAI", offline, .offline)
    }

    @Test func localTcpProbeMeasuresLoopbackHealthWithoutExternalNetwork() async throws {
        let listener = try LoopbackListener()
        let snap = await NetworkMonitor(endpoints: [listener.address]).probe(force: true)
        #expect(snap.isHealthy, "expected healthy loopback probe, got \(snap.status)")
        withExtendedLifetime(listener) {}
    }

    @Test func fallsBackToHostnameProbesWhenRawIpEndpointsFail() async throws {
        // Closed port to simulate blocked raw-IP DoH endpoints (e.g. 1.1.1.1:443 / 8.8.8.8:443)
        let closed = try LoopbackListener.closedAddress()
        let fallback = try LoopbackListener()
        let mon = NetworkMonitor(endpoints: [closed], fallbackHosts: ["localhost:\(fallback.address.port)"])
        let snap = await mon.probe(force: true)
        #expect(snap.isHealthy, "expected healthy status via hostname fallback, got \(snap.status)")
        #expect(snap.notchBadge == nil)
        withExtendedLifetime(fallback) {}
    }

    @Test func reportsOfflineWhenBothPrimaryAndFallbackProbesFail() async throws {
        let closed = try LoopbackListener.closedAddress()
        let snap = await NetworkMonitor(endpoints: [closed], fallbackHosts: [closed.description]).probe(force: true)
        #expect(snap.isOffline, "expected offline when all probes fail, got \(snap.status)")
    }

    @Test func primaryProbesDoNotPenalizeHealthWithUnusedFallbackHosts() async throws {
        let primary = try LoopbackListener()
        let closed = try LoopbackListener.closedAddress()
        let mon = NetworkMonitor(endpoints: [primary.address], fallbackHosts: [closed.description])
        let snap = await mon.probe(force: true)
        #expect(snap.isHealthy, "expected healthy primary probe without fallback penalty, got \(snap.status)")
        withExtendedLifetime(primary) {}
    }

    // MARK: Swift only

    @Test func statusFormat() throws {
        #expect(try JSONValue(encoding: [NetworkStatus.unknown]) == ["unknown"])
        let weak = NetworkStatus.degraded(rttMs: 5, lossPct: 50, detail: "d")
        #expect(try JSONValue(encoding: weak) == ["degraded": ["rtt_ms": 5, "loss_pct": 50, "detail": "d"]])
        #expect(try roundTrip(weak) == weak)
    }
}
