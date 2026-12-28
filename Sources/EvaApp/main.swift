import EvaAccessibility
import EvaCore
import EvaVoice
import Foundation

// The main thread must not be inside a main-queue job when `NSApplication` runs, or no other main-queue
// work would ever run. So nothing here may `await`.

let command: Command
do {
    command = try Command.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    printError("\(error.localizedDescription)\n\nRun `eva --help` for the commands.")
    exit(2)
}

do {
    switch command {
    case .gui(let background): MainActor.assumeIsolated { runGui(background: background) }
    case .run(let options): MainActor.assumeIsolated { runDesktopTask(options) }
    case .notchDemo: MainActor.assumeIsolated { runNotchDemo() }
    case .uiaDump(let maxNodes): runToEnd { try await runUiaDump(maxNodes) }
    case .providers(let discover): runToEnd { await runProvidersProbe(discover: discover) }
    case .netCheck: runToEnd { await runNetCheck() }
    case .uiaHelper: runToEnd { try await runUiaHelperStdio() }
    case .testStt(let wav): try runTestStt(wav)
    case .testMic(let ms): print(try probeMicrophone(durationMs: ms))
    case .connect(let client, let dryRun):
        try runConnect(client, dryRun: dryRun)
        if !dryRun { printError("Note: `eva mcp` is not available yet in this build, so the clients cannot reach Eva until it is.") }
    case .releaseKeygen(let out):
        let publicKey = try generateSigningKeypair(URL(filePath: out))
        print("Saved offline Ed25519 private key to \(out)")
        print("Keep that private key OFF GitHub. Embed this public key in builds:")
        print("EVA_RELEASE_PUBKEY=\(publicKey)")
    case .signRelease(let key, let tag, let file, let out):
        let signed = try signReleaseFile(
            URL(filePath: key), tag: tag, installer: URL(filePath: file), sigOut: out.map { URL(filePath: $0) })
        print("Signed \(file) (sha256: \(signed.sha256Hex)) -> \(signed.path.path)")
    case .setApiKey: setApiKey()
    case .testApi: runToEnd { await testApi() }
    case .unavailable(let name): fail("`eva \(name)` is not available yet in the Swift build.")
    case .help: print(Command.helpText)
    case .version: print("eva \(evaVersion)")
    }
} catch {
    fail(error.localizedDescription)
}
