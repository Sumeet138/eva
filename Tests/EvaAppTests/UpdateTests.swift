import CryptoKit
import EvaCore
import Foundation
import Testing
@testable import EvaApp

private let digest = "sha256:" + String(repeating: "a", count: 64)

private func release(_ tag: String) -> Release {
    Release(tagName: tag, draft: false, prerelease: false, assets: [
        Asset(name: AppPackage.asset, size: 5, digest: digest),
        Asset(name: updateSigAsset, size: 160, digest: nil),
    ])
}

@Test func stableUpgradesRequireMatchingAssetDigestAndSignatureAsset() throws {
    #expect(try candidate(release("v0.0.1")) == nil)
    #expect(try candidate(release("v99.0.0-beta.1")) == nil)
    #expect(try candidate(release(evaVersion)) == nil)
    let ok = try #require(try candidate(release("v99.0.0")))
    #expect(ok.url.hasSuffix("/v99.0.0/\(AppPackage.asset)"))
    #expect(ok.sigUrl.hasSuffix("/v99.0.0/\(updateSigAsset)"))

    var noDigest = release("v99.0.0")
    noDigest.assets[0].digest = nil
    #expect(throws: (any Error).self) { try candidate(noDigest) }

    // Missing detached Ed25519 signature asset MUST be rejected!
    var noSig = release("v99.0.0")
    noSig.assets.removeLast()
    #expect(throws: (any Error).self) { try candidate(noSig) }

    #expect(throws: (any Error).self) { try candidate(release("../other")) }
}

@Test func draftsPrereleasesBuildTagsAndOversizedAssetsAreRefused() throws {
    var draft = release("v99.0.0")
    draft.draft = true
    #expect(try candidate(draft) == nil)
    var pre = release("v99.0.0")
    pre.prerelease = true
    #expect(try candidate(pre) == nil)
    #expect(try candidate(release("v99.0.0+build.1")) == nil)
    for bad in ["v99.0", "v99.0.0.0", "v099.0.0", "v99.0.0-01", "99.0.0 "] {
        #expect(throws: (any Error).self) { try candidate(release(bad)) }
    }
    for size in [0, updateLimit + 1] {
        var wrong = release("v99.0.0")
        wrong.assets[0].size = size
        #expect(throws: (any Error).self) { try candidate(wrong) }
    }
    for size in [0, updateSigLimit + 1] {
        var wrong = release("v99.0.0")
        wrong.assets[1].size = size
        #expect(throws: (any Error).self) { try candidate(wrong) }
    }
    var badDigest = release("v99.0.0")
    badDigest.assets[0].digest = "sha256:abc"
    #expect(throws: (any Error).self) { try candidate(badDigest) }
}

@Test func ed25519ReleaseSigningRejectsTamperedBinaryWrongTagAndForgedKey() throws {
    let dir = TempDir("eva-ed25519")
    let keyPath = dir.file("release.key")
    let installer = dir.file(AppPackage.asset)
    try Data("legitimate-installer-bytes".utf8).write(to: installer)

    let pubkey = try decodeHex(try generateSigningKeypair(keyPath))
    let otherPubkey = try decodeHex(try generateSigningKeypair(dir.file("attacker.key")))

    let (sigPath, shaHex) = try signReleaseFile(keyPath, tag: "v3.0.0", installer: installer)
    let sig = try parseSignatureBytes(try String(contentsOf: sigPath, encoding: .utf8))
    let size: UInt64 = 26

    func verify(_ key: [UInt8], _ tag: String, _ size: UInt64, _ hash: String) throws {
        try verifyReleaseSignature(key, tag: tag, asset: AppPackage.asset, size: size, sha256Hex: hash, signature: sig)
    }
    // 1. Valid signature passes
    try verify(pubkey, "v3.0.0", size, shaHex)
    // 2. Compromised GitHub account substituting malicious bytes + matching SHA-256 fails!
    let evilHash = encodeHex(SHA256.hash(data: Data("malware-bytes".utf8)))
    #expect(throws: (any Error).self) { try verify(pubkey, "v3.0.0", 13, evilHash) }
    // 3. Version rollback / tag relabeling fails!
    #expect(throws: (any Error).self) { try verify(pubkey, "v3.0.1", size, shaHex) }
    // 4. Signature verified against wrong public key fails!
    #expect(throws: (any Error).self) { try verify(otherPubkey, "v3.0.0", size, shaHex) }
}

/// A throwaway test key and signature made by another Ed25519 library.
private let ringPkcs8 = "3051020101300506032b657004220420597506d7b05d69884dd261e6a5dcb1983780bef7ad074e25cd8eeb3311fbadf0812100862e68a6cafc0645900cd6717c0cc313050ed8e6730a113160e6d357806d12b3"
private let ringPub = "862e68a6cafc0645900cd6717c0cc313050ed8e6730a113160e6d357806d12b3"
private let ringSig = "fcc8f2fd356333f2593bd468a0d7508797d4479fba0e39fe8c851e3bb4f875a3a87d2bfa506ed5a30d771a415772c09a6edaa202e367379e94b0187c4a70240d"

@Test func aSignatureAndKeyFileMadeByAnotherLibraryWorkHere() throws {
    let hash = String(repeating: "ab", count: 32)
    #expect(canonicalReleasePayload(" v3.0.0 ", AppPackage.asset, 26, hash.uppercased())
        == Data("eva-release-v1\ntag=v3.0.0\nasset=Eva-macOS-arm64.zip\nsize=26\nsha256=\(hash)\n".utf8))
    try verifyReleaseSignature(
        try decodeHex(ringPub), tag: "v3.0.0", asset: AppPackage.asset, size: 26, sha256Hex: hash,
        signature: try parseSignatureBytes(ringSig))

    let dir = TempDir()
    let installer = dir.file(AppPackage.asset)
    try Data("legitimate-installer-bytes".utf8).write(to: installer)
    let key = dir.file("release.key")
    try Data("# comment\n\(Data(try decodeHex(ringPkcs8)).base64EncodedString())\n".utf8).write(to: key)
    let (sigPath, sha) = try signReleaseFile(key, tag: "v3.0.0", installer: installer)
    try verifyReleaseSignature(
        try decodeHex(ringPub), tag: "v3.0.0", asset: AppPackage.asset, size: 26, sha256Hex: sha,
        signature: try parseSignatureBytes(try String(contentsOf: sigPath, encoding: .utf8)))
}

@Test func signatureFilesAcceptHexOrBase64AndNothingElse() throws {
    let bytes = [UInt8](0..<64)
    let base64 = Data(bytes).base64EncodedString()
    #expect(try parseSignatureBytes("# c\n\n  \(encodeHex(bytes))  \n") == bytes)
    #expect(try parseSignatureBytes(base64) == bytes)
    for bad in ["", "# only a comment\n", "zz", String(base64.dropLast()), Data(bytes.dropLast()).base64EncodedString()] {
        #expect(throws: (any Error).self) { try parseSignatureBytes(bad) }
    }
}

@Test func onlyAWellFormedKeyCanBePinned() throws {
    #expect(try parsePubkeyHex("  ") == nil)
    #expect(try parsePubkeyHex(ringPub)?.count == 32)
    #expect(throws: (any Error).self) { try parsePubkeyHex("abcd") }
    #expect(throws: (any Error).self) { try parsePubkeyHex("+1" + String(repeating: "a", count: 62)) }
    // This source tree pins no key, so updates fail closed.
    #expect(try pinnedReleasePubkey() == nil)
}

// MARK: The whole flow, without a network

private struct FakeTransport: UpdateTransport {
    var responses: [String: (Int, Data)]
    let asked = Box<[String]>([])

    func get(_ url: URL, timeout: TimeInterval, onChunk: @escaping @Sendable (Data) throws -> Void) async throws -> Int {
        asked.with { $0.append(url.absoluteString) }
        guard let (status, body) = responses.first(where: { url.absoluteString.hasSuffix($0.key) })?.value else { return 404 }
        if status < 400 { try onChunk(body) }
        return status
    }
}

private func published(_ installer: Data, signedBytes: Data, key: Curve25519.Signing.PrivateKey) throws -> FakeTransport {
    let hash = encodeHex(SHA256.hash(data: signedBytes))
    let payload = canonicalReleasePayload("v99.0.0", AppPackage.asset, UInt64(signedBytes.count), hash)
    let sig = Data((encodeHex(try key.signature(for: payload)) + "\n").utf8)
    let json = """
        {"tag_name":"v99.0.0","draft":false,"prerelease":false,"assets":[
          {"name":"\(AppPackage.asset)","size":\(signedBytes.count),"digest":"sha256:\(hash)"},
          {"name":"\(updateSigAsset)","size":\(sig.count),"digest":null}]}
        """
    return FakeTransport(responses: [
        "/releases/latest": (200, Data(json.utf8)),
        "/\(updateSigAsset)": (200, sig),
        "/\(AppPackage.asset)": (200, installer),
    ])
}

private func updater(
    _ transport: FakeTransport, _ dir: TempDir, key: Curve25519.Signing.PrivateKey?,
    installedPath: URL? = nil, launched: Box<[URL]> = Box([])
) -> Updates {
    var environment = Updates.Environment()
    environment.transport = transport
    environment.pubkey = { key.map { [UInt8]($0.publicKey.rawRepresentation) } }
    environment.updatesDir = { dir.url.appending(path: "Updates", directoryHint: .isDirectory) }
    environment.installedPath = {
        guard let installedPath else { throw EvaError("not installed") }
        return installedPath
    }
    environment.launch = { url in launched.with { $0.append(url) } }
    return Updates(environment)
}

@Test func withoutAPinnedKeyNothingIsRequested() async throws {
    let transport = FakeTransport(responses: [:])
    let updates = updater(transport, TempDir(), key: nil)
    #expect(try await updates.check().hasPrefix("Signed auto-updates require"))
    #expect(transport.asked.value.isEmpty)
    #expect(!updates.ready())
}

@Test func aSignedReleaseIsStagedOnce() async throws {
    let key = Curve25519.Signing.PrivateKey()
    let bytes = Data("new build".utf8)
    let transport = try published(bytes, signedBytes: bytes, key: key)
    let dir = TempDir()
    let updates = updater(transport, dir, key: key)
    #expect(try await updates.check() == "Version 99.0.0 ready (verified signature)")
    #expect(updates.ready())
    let file = try #require(updates.staged).file
    #expect(try Data(contentsOf: file) == bytes)
    #expect(try await updates.check() == "Version 99.0.0 ready")
    #expect(transport.asked.value.count == 3)

    // Not installed and no restart asked for: the download is dropped quietly.
    try updates.finish()
    #expect(!updates.ready())
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func substitutedOrOversizedInstallersAndForgedKeysAreNeverStaged() async throws {
    let key = Curve25519.Signing.PrivateKey()
    let signed = Data("new build".utf8)
    for installer in ["bad build", "new build plus more", "short"] {
        let updates = updater(try published(Data(installer.utf8), signedBytes: signed, key: key), TempDir(), key: key)
        await #expect(throws: (any Error).self) { try await updates.check() }
        #expect(!updates.ready())
    }
    // A forged signature stops the check before the installer is requested.
    let transport = try published(signed, signedBytes: signed, key: Curve25519.Signing.PrivateKey())
    let updates = updater(transport, TempDir(), key: key)
    await #expect(throws: (any Error).self) { try await updates.check() }
    #expect(transport.asked.value.count == 2)
    #expect(!updates.ready())
}

@Test func missingReleasesAndServerErrorsAreReported() async throws {
    let key = Curve25519.Signing.PrivateKey()
    let none = updater(FakeTransport(responses: [:]), TempDir(), key: key)
    #expect(try await none.check() == "No public release yet")
    let failing = updater(FakeTransport(responses: ["/releases/latest": (500, Data())]), TempDir(), key: key)
    await #expect(throws: (any Error).self) { try await failing.check() }
    // A failure releases the lock for the next check.
    await #expect(throws: (any Error).self) { try await failing.check() }
}

@Test func theRealTransportRefusesPlainHttp() async throws {
    await #expect(throws: EvaError("Updates require HTTPS")) {
        try await HttpsTransport().get(URL(string: "http://example.invalid/x")!, timeout: 1) { _ in }
    }
}

// MARK: Macos

@Test func updateSwapsTheBundleAndKeepsItWhenTheArchiveIsBad() throws {
    let root = TempDir("eva-bundle")
    let installed = root.url.appending(path: "Applications/Eva.app", directoryHint: .isDirectory)
    let built = root.url.appending(path: "build/Eva.app", directoryHint: .isDirectory)
    for (bundle, data) in [(installed, "old"), (built, "new")] {
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data(data.utf8).write(to: bundle.appending(path: "app"))
    }
    let zip = root.file(AppPackage.asset)
    try Data("broken".utf8).write(to: zip)
    #expect(throws: (any Error).self) { try AppPackage.replaceBundle(installed, archive: zip) }
    #expect(try String(contentsOf: installed.appending(path: "app"), encoding: .utf8) == "old")

    #expect(try AppPackage.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", built.path, zip.path]))
    try AppPackage.replaceBundle(installed, archive: zip)
    #expect(try String(contentsOf: installed.appending(path: "app"), encoding: .utf8) == "new")
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.appending(path: "Applications").path).count == 1)
}

@Test func theInstalledPathIsTheEnclosingBundle() throws {
    let inside = URL(filePath: "/Applications/Eva.app/Contents/MacOS/eva")
    #expect(try AppPackage.installedPath(executable: inside).path == "/Applications/Eva.app")
    #expect(throws: (any Error).self) { try AppPackage.installedPath(executable: URL(filePath: "/usr/local/bin/eva")) }
}
