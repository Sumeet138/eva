import EvaCore
import EvaProviders
import Foundation
import Testing
@testable import EvaApp

@Test func brewInstallDisablesAutoUpdate() {
    let cmd = Dependencies.brewInstallCommand(URL(filePath: "/opt/homebrew/bin/brew"), "--cask antigravity-cli")
    #expect(cmd.args == ["install", "--cask", "antigravity-cli"])
    #expect(cmd.env["NONINTERACTIVE"] == "1")
    #expect(cmd.env["HOMEBREW_NO_AUTO_UPDATE"] == "1")
    #expect(cmd.env["HOMEBREW_NO_INSTALL_CLEANUP"] == "1")
    #expect(cmd.env["HOMEBREW_NO_ENV_HINTS"] == "1")
}

@Test func accountScriptPassesArgumentsAndReportsTheExitCode() throws {
    let dir = TempDir("eva account's")
    let (script, status) = (dir.file("run"), dir.file("status"))
    let env = ["CODEX_HOME": "/tmp/it's here"]
    for (test, code) in [("test \"$CODEX_HOME\" = \"/tmp/it's here\" && test -z \"$EVA_LEAK\"", "0\n"), ("exit 3", "3\n")] {
        try Data(Dependencies.accountScript("/bin/sh", ["-c", test], env, status.path).utf8).write(to: script)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [script.path]
        process.environment = ProcessInfo.processInfo.environment.merging(["EVA_LEAK": "1"]) { $1 }
        try process.run()
        process.waitUntilExit()
        #expect(try String(contentsOf: status, encoding: .utf8) == code)
    }
}

@Test func authCommandsUseTheVendorEntrypoint() throws {
    for kind: ProviderKind in [.antigravity, .codex, .cursor, .grok, .kiro] {
        #expect(try Dependencies.authArgs(kind, logout: true) == ["logout"])
        #expect(try Dependencies.authArgs(kind, logout: false) == ["login"])
    }
    for kind: ProviderKind in [.claude, .openCode] {
        #expect(try Dependencies.authArgs(kind, logout: true) == ["auth", "logout"])
        #expect(try Dependencies.authArgs(kind, logout: false) == ["auth", "login"])
    }
    #expect(throws: (any Error).self) { try Dependencies.authArgs(.openAiByok, logout: true) }
}

@Test func everySubscriptionHasAnInstallPath() {
    for kind in ProviderKind.allByos {
        #expect(Dependencies.package(kind) != nil || Dependencies.guide(kind) != nil)
        #expect(loginCommandForProvider(kind).splitWhitespace().first == commandForProvider(kind))
    }
}

/// A `System` in which nothing leaves the process.
private func fakeSystem(installed: Bool, signedIn: Box<Bool?>, log: Box<[String]>) -> Dependencies.System {
    var system = Dependencies.System()
    let present = Box(installed)
    system.resolve = { present.value ? URL(filePath: "/fake/\($0)") : nil }
    system.openURL = { url in log.with { $0.append("open \(url)") } }
    system.install = { name in
        log.with { $0.append("install \(name)") }
        present.with { $0 = true }
    }
    system.signedIn = { _, _, _ in signedIn.value }
    system.accountEnv = { _, _ in [:] }
    system.accountWindow = { _, args, _ in
        log.with { $0.append(args.joined(separator: " ")) }
        signedIn.with { $0 = args.last == "login" }
        return true
    }
    return system
}

@Test func setupInstallsSignsInAndSignsOutThroughTheInjectedSystem() async throws {
    let signedIn = Box<Bool?>(false)
    let log = Box<[String]>([])
    let fresh = fakeSystem(installed: false, signedIn: signedIn, log: log)
    #expect(try await Dependencies.setup(.codex, installed: false, id: nil, logout: false, system: fresh)
        == "Codex installed. Choose Sign in to connect your account.")
    let guided = fakeSystem(installed: false, signedIn: signedIn, log: log)
    #expect(try await Dependencies.setup(.grok, installed: false, id: nil, logout: false, system: guided)
        == "Follow the provider instructions, then refresh models.")
    #expect(log.value == ["install --cask codex", "open https://docs.x.ai/"])
    await #expect(throws: EvaError("Provider not installed.")) {
        try await Dependencies.setup(.codex, installed: false, id: nil, logout: true, system: guided)
    }

    let system = fakeSystem(installed: true, signedIn: signedIn, log: log)
    let short = ProviderKind.codex.shortName
    #expect(try await Dependencies.setup(.codex, installed: true, id: nil, logout: false, system: system)
        == "\(short) signed in.")
    #expect(try await Dependencies.setup(.codex, installed: true, id: nil, logout: false, system: system)
        == "\(short) is signed in.")
    #expect(try await Dependencies.setup(.codex, installed: true, id: nil, logout: true, system: system)
        == "\(short) signed out.")
    #expect(Array(log.value.dropFirst(2)) == ["login", "logout"])
}

@Test func anUnfinishedSignInFailsAndAnUnknownStateIsSaid() async throws {
    let log = Box<[String]>([])
    var system = fakeSystem(installed: true, signedIn: Box(false), log: log)
    system.accountWindow = { _, _, _ in false }
    await #expect(throws: (any Error).self) {
        try await Dependencies.setup(.claude, installed: true, id: nil, logout: false, system: system)
    }
    system.signedIn = { _, _, _ in nil }
    system.accountWindow = { _, _, _ in true }
    #expect(try await Dependencies.setup(.claude, installed: true, id: nil, logout: false, system: system)
        .hasSuffix("account window closed. Check your provider to confirm."))
}

@Test func antigravitySignInFinishesBeforeItsTerminalCloses() async throws {
    let signedIn = Box<Bool?>(false)
    var system = fakeSystem(installed: true, signedIn: signedIn, log: Box([]))
    system.pollInterval = .milliseconds(10)
    system.accountWindow = { _, _, _ in
        signedIn.with { $0 = true }
        try await Task.sleep(for: .seconds(30))
        return false
    }
    let started = ContinuousClock.now
    #expect(try await Dependencies.setup(.antigravity, installed: true, id: nil, logout: false, system: system)
        == "Signed in.")
    #expect(ContinuousClock.now - started < .seconds(10))
}
