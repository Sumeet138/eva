// Stable public GitHub releases only.
//
// Security model:
// - GitHub's asset digest alone is NOT sufficient because a compromised GitHub account can
//   upload both a malicious installer and its matching SHA-256 digest.
// - Auto-updates therefore REQUIRE a detached Ed25519 signature asset (`<asset>.sig`)
//   signed with the maintainer's **off-GitHub** private key over a canonical domain-separated
//   manifest binding `(tag, asset, size, sha256)`.
// - Builds without a pinned signing public key (`pinnedReleasePubkeyHex`) fail **closed** and ask
//   the user to update manually rather than silently trusting unsigned GitHub hashes.
import CryptoKit
import Darwin
import EvaCore
import Foundation

/// The app's version. `scripts/build-app.sh` reads it from here.
public let evaVersion = "3.0.0"

let updateRepo = "Sumeet138/eva"
let updateLimit: UInt64 = 128 * 1024 * 1024
let updateSigLimit: UInt64 = 4096
let updateSigAsset = "Eva-macOS-arm64.zip.sig"

/// Compile-time pinned Ed25519 public key (64 hex chars = 32 raw bytes) whose private key
/// is kept strictly **off GitHub** (generated via `eva release-keygen`).
/// Release builds write it here. It is deliberately not read from the environment at run time.
private let pinnedReleasePubkeyHex = ""

public func pinnedReleasePubkey() throws -> [UInt8]? {
    try parsePubkeyHex(pinnedReleasePubkeyHex)
}

func parsePubkeyHex(_ hex: String) throws -> [UInt8]? {
    let raw = hex.trimmed()
    if raw.isEmpty { return nil }
    let bytes: [UInt8]
    do { bytes = try decodeHex(raw) } catch {
        throw EvaError("Invalid pinned Ed25519 release public key hex")
    }
    guard bytes.count == 32 else { throw EvaError("Pinned Ed25519 public key must be 32 bytes (64 hex chars)") }
    return bytes
}

/// Canonical domain-separated signing payload preventing rollback, relabeling, and substitution.
public func canonicalReleasePayload(_ tag: String, _ asset: String, _ size: UInt64, _ sha256Hex: String) -> Data {
    Data("eva-release-v1\ntag=\(tag.trimmed())\nasset=\(asset.trimmed())\nsize=\(size)\nsha256=\(sha256Hex.trimmed().asciiLowercased())\n".utf8)
}

/// Parses a detached `.sig` file (accepts either 128 hex chars or base64 for the 64-byte Ed25519
/// signature, ignoring blank lines and `#` comment lines).
public func parseSignatureBytes(_ raw: String) throws -> [UInt8] {
    guard let token = firstToken(raw) else { throw EvaError("Release signature file is empty") }
    let bytes: [UInt8]
    if token.utf8.count == 128, token.utf8.allSatisfy(isHexDigit) {
        bytes = try decodeHex(token)
    } else if let data = strictBase64(token) {
        bytes = [UInt8](data)
    } else {
        throw EvaError("Release signature is neither valid hex nor base64")
    }
    guard bytes.count == 64 else { throw EvaError("Ed25519 signature must be exactly 64 bytes") }
    return bytes
}

/// Verifies an Ed25519 release signature against the canonical payload.
public func verifyReleaseSignature(
    _ pubkey: [UInt8], tag: String, asset: String, size: UInt64, sha256Hex: String, signature: [UInt8]
) throws {
    let payload = canonicalReleasePayload(tag, asset, size, sha256Hex)
    guard signature.count == 64,
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: Data(pubkey)),
          key.isValidSignature(Data(signature), for: payload)
    else { throw EvaError("Release Ed25519 signature verification failed") }
}

// The PKCS#8 v2 layout for Ed25519 keys.
private let pkcs8Prefix: [UInt8] = [
    0x30, 0x51, 0x02, 0x01, 0x01, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20,
]
private let pkcs8PublicTag: [UInt8] = [0x81, 0x21, 0x00]
/// Some older tools wrap the public key in the wrong tag. Accepted too.
private let pkcs8LegacyPrefix: [UInt8] = [0x30, 0x53] + pkcs8Prefix.dropFirst(2)
private let pkcs8LegacyPublicTag: [UInt8] = [0xa1, 0x23, 0x03, 0x21, 0x00]

private func signingKey(pkcs8: [UInt8]) throws -> Curve25519.Signing.PrivateKey {
    for (prefix, tag) in [(pkcs8Prefix, pkcs8PublicTag), (pkcs8LegacyPrefix, pkcs8LegacyPublicTag)] {
        let publicStart = prefix.count + 32 + tag.count
        guard pkcs8.count == publicStart + 32, pkcs8.starts(with: prefix),
              Array(pkcs8[(prefix.count + 32)..<publicStart]) == tag
        else { continue }
        if let key = try? Curve25519.Signing.PrivateKey(
            rawRepresentation: Data(pkcs8[prefix.count..<(prefix.count + 32)])),
            Array(key.publicKey.rawRepresentation) == Array(pkcs8[publicStart...]) {
            return key
        }
    }
    throw EvaError("Invalid Ed25519 PKCS#8 private key")
}

/// Generates a new off-GitHub Ed25519 signing keypair and writes the PKCS#8 private key to `out`.
/// Returns the 64-char hex public key to embed in `pinnedReleasePubkeyHex`.
public func generateSigningKeypair(_ out: URL) throws -> String {
    let key = Curve25519.Signing.PrivateKey()
    let pkcs8 = pkcs8Prefix + [UInt8](key.rawRepresentation) + pkcs8PublicTag + [UInt8](key.publicKey.rawRepresentation)
    let pubHex = encodeHex(key.publicKey.rawRepresentation)
    try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoded = "# Eva offline Ed25519 release signing private key (KEEP OFF GITHUB!)\n# pubkey=\(pubHex)\n\(Data(pkcs8).base64EncodedString())\n"
    do { try Data(encoded.utf8).write(to: out) } catch {
        throw EvaError("Failed to write private key to \(out.path): \(error.localizedDescription)")
    }
    return pubHex
}

/// Signs a built installer offline using a PKCS#8 private key file created by `generateSigningKeypair`,
/// writing `<installer>.sig` right beside it (or to `sigOut`).
public func signReleaseFile(
    _ keyPath: URL, tag: String, installer: URL, sigOut: URL? = nil
) throws -> (path: URL, sha256Hex: String) {
    guard let rawKey = try? String(contentsOf: keyPath, encoding: .utf8) else {
        throw EvaError("Could not read signing key \(keyPath.path)")
    }
    guard let b64 = firstToken(rawKey) else { throw EvaError("Signing key file is empty") }
    guard let pkcs8 = strictBase64(b64) else { throw EvaError("Signing key file is not valid base64 PKCS#8") }
    let key = try signingKey(pkcs8: [UInt8](pkcs8))

    guard let attributes = try? FileManager.default.attributesOfItem(atPath: installer.path),
          let size = (attributes[.size] as? NSNumber)?.uint64Value
    else { throw EvaError("Could not stat installer \(installer.path)") }
    let asset = installer.lastPathComponent.isEmpty ? AppPackage.asset : installer.lastPathComponent
    let sha256Hex = try sha256File(installer)

    let signature = try key.signature(for: canonicalReleasePayload(tag, asset, size, sha256Hex))
    let dest = sigOut ?? URL(filePath: installer.path + ".sig", directoryHint: .notDirectory)
    let content = "# eva-release-v1 tag=\(tag) asset=\(asset) size=\(size) sha256=\(sha256Hex)\n\(encodeHex(signature))\n"
    do { try Data(content.utf8).write(to: dest) } catch {
        throw EvaError("Could not write signature to \(dest.path): \(error.localizedDescription)")
    }
    return (dest, sha256Hex)
}

func encodeHex(_ bytes: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    for byte in bytes {
        out.append(digits[Int(byte >> 4)])
        out.append(digits[Int(byte & 15)])
    }
    return String(decoding: out, as: UTF8.self)
}

private func isHexDigit(_ byte: UInt8) -> Bool {
    (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
}

func decodeHex(_ text: String) throws -> [UInt8] {
    let bytes = Array(text.utf8)
    guard bytes.count % 2 == 0 else { throw EvaError("Hex string must have even length") }
    return try stride(from: 0, to: bytes.count, by: 2).map { i in
        guard isHexDigit(bytes[i]), isHexDigit(bytes[i + 1]),
              let value = UInt8(String(decoding: bytes[i...(i + 1)], as: UTF8.self), radix: 16)
        else { throw EvaError("invalid digit found in string") }
        return value
    }
}

/// The first line that is neither blank nor a `#` comment.
private func firstToken(_ raw: String) -> String? {
    raw.textLines().map { $0.trimmed() }.first { !$0.isEmpty && !$0.startsWith("#") }
}

/// Canonical padded base64 only, like the `STANDARD` engine.
private func strictBase64(_ text: String) -> Data? {
    guard let data = Data(base64Encoded: text), data.base64EncodedString().utf8.elementsEqual(text.utf8) else { return nil }
    return data
}

func sha256File(_ file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
    return encodeHex(hash.finalize())
}

// MARK: Release selection

struct Release: Decodable {
    var tagName: String
    var draft: Bool
    var prerelease: Bool
    var assets: [Asset]
    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name", draft, prerelease, assets
    }
}

struct Asset: Decodable {
    var name: String
    var size: UInt64
    var digest: String?
}

/// The parts of a semantic version that decide whether a release is an upgrade.
struct Version: Equatable, CustomStringConvertible {
    var major: UInt64, minor: UInt64, patch: UInt64
    var pre: String, build: String

    init(parsing text: String) throws {
        let error = EvaError("Invalid version: \(text)")
        var rest = Substring(text)
        func split(_ separator: Character) -> String? {
            guard let at = rest.unicodeScalars.firstIndex(of: separator.unicodeScalars.first!) else { return nil }
            let tail = String(rest.unicodeScalars[rest.unicodeScalars.index(after: at)...])
            rest = Substring(rest.unicodeScalars[..<at])
            return tail
        }
        let build = split("+")
        let pre = split("-")
        func isDigits(_ s: some StringProtocol) -> Bool { !s.isEmpty && s.utf8.allSatisfy { (0x30...0x39).contains($0) } }
        func identifiers(_ s: String, strictNumbers: Bool) -> Bool {
            s.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
                !part.isEmpty
                    && part.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "-") }
                    && !(strictNumbers && isDigits(part) && part.count > 1 && part.first == "0")
            }
        }
        let numbers = try rest.split(separator: ".", omittingEmptySubsequences: false).map { part -> UInt64 in
            guard isDigits(part), part.count == 1 || part.first != "0", let n = UInt64(part) else { throw error }
            return n
        }
        guard numbers.count == 3,
              pre.map({ identifiers($0, strictNumbers: true) }) ?? true,
              build.map({ identifiers($0, strictNumbers: false) }) ?? true
        else { throw error }
        (major, minor, patch) = (numbers[0], numbers[1], numbers[2])
        self.pre = pre ?? ""
        self.build = build ?? ""
    }

    var description: String {
        "\(major).\(minor).\(patch)" + (pre.isEmpty ? "" : "-\(pre)") + (build.isEmpty ? "" : "+\(build)")
    }

    /// Whether this plain release (no pre-release or build tag) comes after `current`.
    func isUpgrade(over current: Version) -> Bool {
        let (a, b) = ([major, minor, patch], [current.major, current.minor, current.patch])
        if a != b { return b.lexicographicallyPrecedes(a) }
        return !current.pre.isEmpty
    }
}

struct Candidate {
    var tagName: String
    var version: Version
    var url: String
    var sigUrl: String
    var size: UInt64
    var sigSize: UInt64
    var hash: String
}

func candidate(_ release: Release, current: String = evaVersion) throws -> Candidate? {
    if release.draft || release.prerelease { return nil }
    let tag = release.tagName
    let version = try Version(parsing: tag.strippingPrefix("v").map(String.init) ?? tag)
    if !version.pre.isEmpty || !version.build.isEmpty { return nil }
    if !version.isUpgrade(over: try Version(parsing: current)) { return nil }
    guard let asset = release.assets.first(where: { $0.name.utf8.elementsEqual(AppPackage.asset.utf8) }) else {
        throw EvaError("Release has no installer for this computer")
    }
    guard asset.size >= 1, asset.size <= updateLimit else { throw EvaError("Unexpected installer size") }
    guard let sigAsset = release.assets.first(where: { $0.name.utf8.elementsEqual(updateSigAsset.utf8) }) else {
        throw EvaError("Release is missing detached Ed25519 signature (Eva-Setup.exe.sig)")
    }
    guard sigAsset.size >= 1, sigAsset.size <= updateSigLimit else { throw EvaError("Unexpected signature size") }
    guard let hash = asset.digest?.strippingPrefix("sha256:").map(String.init) else {
        throw EvaError("No GitHub SHA-256 digest")
    }
    guard hash.utf8.count == 64, hash.utf8.allSatisfy(isHexDigit) else { throw EvaError("Invalid installer digest") }
    return Candidate(
        tagName: tag, version: version,
        url: "https://github.com/\(updateRepo)/releases/download/\(tag)/\(AppPackage.asset)",
        sigUrl: "https://github.com/\(updateRepo)/releases/download/\(tag)/\(updateSigAsset)",
        size: asset.size, sigSize: sigAsset.size, hash: hash.asciiLowercased())
}

// MARK: Network

protocol UpdateTransport: Sendable {
    /// Streams the body of a successful response into `onChunk` and returns the HTTP status.
    /// An error thrown by `onChunk` stops the transfer and is rethrown.
    func get(_ url: URL, timeout: TimeInterval, onChunk: @escaping @Sendable (Data) throws -> Void) async throws -> Int
}

/// HTTPS only, including after redirects.
struct HttpsTransport: UpdateTransport {
    func get(_ url: URL, timeout: TimeInterval, onChunk: @escaping @Sendable (Data) throws -> Void) async throws -> Int {
        guard url.scheme?.lowercased() == "https" else { throw EvaError("Updates require HTTPS") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpAdditionalHeaders = ["User-Agent": "Eva/\(evaVersion)"]
        let delegate = StreamDelegate(onChunk)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// URLSession calls a delegate on one serial queue, which guards the state here.
private final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let onChunk: @Sendable (Data) throws -> Void
    var continuation: CheckedContinuation<Int, any Error>?
    private var status = 0
    private var failure: (any Error)?

    init(_ onChunk: @escaping @Sendable (Data) throws -> Void) { self.onChunk = onChunk }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if request.url?.scheme?.lowercased() == "https" {
            completionHandler(request)
        } else {
            failure = EvaError("Updates require HTTPS")
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, status < 400 else { return }
        do { try onChunk(data) } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error = failure ?? error { continuation?.resume(throwing: error) } else { continuation?.resume(returning: status) }
        continuation = nil
    }
}

// MARK: Staging and installing

struct Pending {
    var file: URL
    var hash: String
    var version: Version
}

/// One async caller at a time.
private actor Gate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

/// Shared update state. The app uses `Updates.shared`.
public final class Updates: @unchecked Sendable {
    public static let shared = Updates()

    struct Environment: Sendable {
        var transport: any UpdateTransport = HttpsTransport()
        var pubkey: @Sendable () throws -> [UInt8]? = { try pinnedReleasePubkey() }
        var updatesDir: @Sendable () throws -> URL = { try AppPackage.updatesDir() }
        var currentVersion = evaVersion
        var installedPath: @Sendable () throws -> URL = { try AppPackage.installedPath() }
        var launch: @Sendable (URL) throws -> Void = { try AppPackage.launch($0) }
    }

    private let environment: Environment
    private let gate = Gate()
    private let lock = NSLock()
    private var pending: Pending?
    private var restartRequested = false

    init(_ environment: Environment = Environment()) { self.environment = environment }

    /// Looks for a newer release, and downloads and verifies it. Returns the status line to show.
    public func check() async throws -> String {
        await gate.enter()
        do {
            let result = try await checkOnce()
            await gate.leave()
            return result
        } catch {
            await gate.leave()
            throw error
        }
    }

    var staged: Pending? { lock.withLock { pending } }

    private func checkOnce() async throws -> String {
        if let pending = staged { return "Version \(pending.version) ready" }
        // Fail CLOSED when no off-GitHub Ed25519 public key is pinned in this build!
        guard let pubkey = try environment.pubkey() else {
            return "Signed auto-updates require an off-GitHub signing key in this build. Check GitHub Releases manually."
        }
        let (status, body) = try await fetch("https://api.github.com/repos/\(updateRepo)/releases/latest")
        if status == 404 { return "No public release yet" }
        try ensureSuccess(status)
        let release = try JSONDecoder().decode(Release.self, from: body)
        guard let next = try candidate(release, current: environment.currentVersion) else { return "Up to date" }

        // 1. Download and verify the detached off-GitHub Ed25519 signature BEFORE downloading the installer!
        let (sigStatus, sigData) = try await fetch(next.sigUrl, limit: updateSigLimit, over: "Unexpected signature file size")
        try ensureSuccess(sigStatus)
        guard UInt64(sigData.count) == next.sigSize, UInt64(sigData.count) <= updateSigLimit else {
            throw EvaError("Unexpected signature file size")
        }
        guard let sigText = String(data: sigData, encoding: .utf8) else { throw EvaError("Signature file is not UTF-8") }
        let signature = try parseSignatureBytes(sigText)
        try verifyReleaseSignature(
            pubkey, tag: next.tagName, asset: AppPackage.asset, size: next.size, sha256Hex: next.hash, signature: signature)

        // 2. Download installer and verify exact byte size + SHA-256 matching the signed manifest!
        let dir = try environment.updatesDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "\(getpid()).download", directoryHint: .notDirectory)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw EvaError("Could not create \(file.path)")
        }
        let sink = try Sink(file, limit: next.size)
        let url = try parseURL(next.url)
        let downloaded = try await environment.transport.get(url, timeout: 120) { try sink.write($0) }
        try ensureSuccess(downloaded)
        let (size, computed) = try sink.finish()
        guard size == next.size, computed == next.hash else { throw EvaError("Update hash verification failed") }
        // Re-verify Ed25519 signature against the actually computed local digest before staging!
        try verifyReleaseSignature(
            pubkey, tag: next.tagName, asset: AppPackage.asset, size: size, sha256Hex: computed, signature: signature)

        let label = "Version \(next.version) ready (verified signature)"
        lock.withLock { pending = Pending(file: file, hash: next.hash, version: next.version) }
        return label
    }

    private func parseURL(_ text: String) throws -> URL {
        guard let url = URL(string: text) else { throw EvaError("Invalid update address") }
        return url
    }

    private func ensureSuccess(_ status: Int) throws {
        if status >= 400 { throw EvaError("HTTP status \(status) from the update server") }
    }

    private func fetch(_ address: String, limit: UInt64 = .max, over: String = "") async throws -> (Int, Data) {
        let box = Body(limit: limit, message: over)
        let status = try await environment.transport.get(try parseURL(address), timeout: 15) { try box.append($0) }
        return (status, box.data)
    }

    public func ready() -> Bool { staged != nil }

    /// Ask `finish` to start the new copy.
    public func restart() { lock.withLock { restartRequested = true } }

    /// Installs a staged update. Call while quitting.
    public func finish() throws {
        let (next, restart) = lock.withLock { () -> (Pending?, Bool) in
            defer { pending = nil }
            return (pending, restartRequested)
        }
        guard let next else { return }
        try install(next, restart: restart)
    }

    private func install(_ next: Pending, restart: Bool) throws {
        defer { try? FileManager.default.removeItem(at: next.file) }
        let target: URL
        do {
            target = try environment.installedPath()
        } catch {
            if restart { throw error }
            return
        }
        try verifyFile(next.file, next.hash)
        try AppPackage.replaceBundle(target, archive: next.file)
        if restart { try environment.launch(target) }
    }
}

func verifyFile(_ file: URL, _ expected: String) throws {
    guard try sha256File(file) == expected else { throw EvaError("Update changed after download") }
}

private final class Body: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: UInt64
    private let message: String
    private var bytes = Data()

    init(limit: UInt64, message: String) {
        self.limit = limit
        self.message = message
    }

    var data: Data { lock.withLock { bytes } }

    func append(_ chunk: Data) throws {
        try lock.withLock {
            bytes.append(chunk)
            if UInt64(bytes.count) > limit { throw EvaError(message) }
        }
    }
}

/// Writes the installer to disk while hashing it, refusing anything past the signed size.
private final class Sink: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let limit: UInt64
    private var hash = SHA256()
    private var size: UInt64 = 0

    init(_ file: URL, limit: UInt64) throws {
        handle = try FileHandle(forWritingTo: file)
        self.limit = limit
    }

    func write(_ chunk: Data) throws {
        try lock.withLock {
            size += UInt64(chunk.count)
            guard size <= limit else { throw EvaError("Unexpected response size") }
            hash.update(data: chunk)
            try handle.write(contentsOf: chunk)
        }
    }

    func finish() throws -> (UInt64, String) {
        try lock.withLock {
            try handle.close()
            return (size, encodeHex(hash.finalize()))
        }
    }
}
