// Only install the provider chosen by the user. Leave sign-in to the vendor CLI.
import Darwin
import EvaCore
import EvaDesktop
import EvaProviders
import Foundation

public enum Dependencies {
    public static let installNote = "Homebrew will install the CLI."
    static let brewInstallTimeout: Duration = .seconds(5 * 60)

    public static func package(_ kind: ProviderKind) -> String? {
        switch kind {
        case .codex: "--cask codex"
        case .antigravity: "--cask antigravity-cli"
        case .claude: "--cask claude-code"
        case .openCode: "--formula opencode"
        default: nil
        }
    }

    static func guide(_ kind: ProviderKind) -> String? {
        switch kind {
        case .cursor: "https://cursor.com/docs/cli/installation"
        case .kiro: "https://kiro.dev/docs/cli/"
        case .grok: "https://docs.x.ai/"
        case .pi: "https://pi.dev/"
        default: nil
        }
    }

    /// `env` is what is added to the inherited environment.
    struct Command: Equatable {
        var executable: URL
        var args: [String]
        var env: [String: String]
    }

    static func brewInstallCommand(_ brew: URL, _ package: String) -> Command {
        Command(
            executable: brew, args: ["install"] + package.split(separator: " ").map(String.init),
            env: [
                "NONINTERACTIVE": "1", "HOMEBREW_NO_AUTO_UPDATE": "1",
                "HOMEBREW_NO_INSTALL_CLEANUP": "1", "HOMEBREW_NO_ENV_HINTS": "1",
            ])
    }

    /// Kills the process on timeout or cancellation.
    static func installPackage(_ package: String) async throws {
        guard let brew = resolveExecutable("brew") else {
            try AppCatalog.openUrl("https://brew.sh")
            throw EvaError("Install Homebrew, then retry.")
        }
        let command = brewInstallCommand(brew, package)
        let process = Process()
        process.executableURL = command.executable
        process.arguments = command.args
        process.environment = ProcessInfo.processInfo.environment.merging(command.env) { $1 }
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { throw EvaError("Homebrew could not start: \(error.localizedDescription)") }
        let deadline = ContinuousClock.now + brewInstallTimeout
        while process.isRunning {
            if ContinuousClock.now >= deadline {
                process.terminate()
                throw EvaError("Homebrew install timed out. Run `brew install \(package)` in Terminal.")
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch {
                process.terminate()
                throw error
            }
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw EvaError("Homebrew could not install it. Run `brew install \(package)` in Terminal.")
        }
    }

    /// Everything `setup` does outside the process. Tests replace all of it.
    struct System: Sendable {
        var resolve: @Sendable (String) -> URL? = { resolveExecutable($0) }
        var openURL: @Sendable (String) throws -> Void = { _ = try AppCatalog.openUrl($0) }
        var install: @Sendable (String) async throws -> Void = { try await installPackage($0) }
        var signedIn: @Sendable (ProviderKind, URL, UUID?) async -> Bool? = { await EvaProviders.signedIn($0, path: $1, id: $2) }
        var accountEnv: @Sendable (ProviderKind, UUID?) throws -> [String: String] = { try EvaProviders.accountEnv($0, id: $1) }
        var accountWindow: @Sendable (URL, [String], [String: String]) async throws -> Bool = {
            try await Dependencies.accountWindow($0, $1, $2)
        }
        var pollInterval: Duration = .seconds(2)
    }

    /// Installs the CLI, or signs in or out of it. Returns the line to show.
    public static func setup(_ kind: ProviderKind, installed: Bool, id: UUID?, logout: Bool) async throws -> String {
        try await setup(kind, installed: installed, id: id, logout: logout, system: System())
    }

    static func setup(
        _ kind: ProviderKind, installed: Bool, id: UUID?, logout: Bool, system: System
    ) async throws -> String {
        guard installed || !logout else { throw EvaError("Provider not installed.") }
        let command = commandForProvider(kind)
        if !installed {
            if let name = package(kind) {
                try await system.install(name)
                guard system.resolve(command) != nil else { throw EvaError("Installed. Restart Eva to find it.") }
                return "\(kind.shortName) installed. Choose Sign in to connect your account."
            }
            guard let url = guide(kind) else { throw EvaError("Use an API key in Controls") }
            try system.openURL(url)
            return "Follow the provider instructions, then refresh models."
        }
        guard let path = system.resolve(command) else {
            throw EvaError("Provider missing. Refresh models and install it again.")
        }
        if !logout, await system.signedIn(kind, path, id) == true { return "\(kind.shortName) is signed in." }
        let args = try authArgs(kind, logout: logout)
        // The vendor owns the interactive OAuth browser/device flow. Never put
        // tokens in the UI, command line, trace, or the parent process environment.
        let env = try system.accountEnv(kind, id)
        let (events, send) = AsyncStream.makeStream(of: Result<Bool, any Error>?.self)
        // Unstructured: the window keeps being watched even if sign-in is confirmed first.
        Task {
            do { send.yield(.success(try await system.accountWindow(path, args, env))) }
            catch { send.yield(.failure(error)) }
        }
        // OAuth may have completed while the CLI is still waiting for its terminal to close.
        let poller = kind == .antigravity ? Task {
            while !Task.isCancelled {
                try await Task.sleep(for: system.pollInterval)
                if await system.signedIn(kind, path, id) == !logout { send.yield(nil) }
            }
        } : nil
        defer { poller?.cancel() }
        var iterator = events.makeAsyncIterator()
        guard let event = await iterator.next() else { throw CancellationError() }
        guard let window = event else { return logout ? "Signed out." : "Signed in." }
        let finished = try window.get()
        let confirmed = await system.signedIn(kind, path, id)
        guard confirmed.map({ $0 != logout }) ?? finished else {
            throw EvaError("Account change unfinished. Try again or refresh models.")
        }
        let label = confirmed == nil
            ? "account window closed. Check your provider to confirm."
            : logout ? "signed out." : "signed in."
        return "\(kind.shortName) \(label)"
    }

    /// Runs the vendor's command in Terminal and reports whether it succeeded.
    static func accountWindow(_ path: URL, _ args: [String], _ env: [String: String]) async throws -> Bool {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "eva-account-\(UUID().hyphenated)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appending(path: "Eva account.command", directoryHint: .notDirectory)
        let status = dir.appending(path: "status", directoryHint: .notDirectory)
        try Data(accountScript(path.path, args, env, status.path).utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        guard try AppPackage.run("/usr/bin/open", ["-a", "Terminal", script.path]) else {
            throw EvaError("Could not open Terminal")
        }
        let started = ContinuousClock.now
        while true {
            try await Task.sleep(for: .milliseconds(500))
            let code = (try? String(contentsOf: status, encoding: .utf8)) ?? ""
            if code.endsWith("\n") || ContinuousClock.now - started >= .seconds(15 * 60 + 1) {
                return code.trimmed() == "0"
            }
        }
    }

    /// Starts from an empty environment like the other provider calls. Only values this app changed
    /// are written out, so inherited secrets never reach the file.
    static func accountScript(_ path: String, _ args: [String], _ env: [String: String], _ status: String) -> String {
        func quote(_ s: String) -> String { "'\(s.replacingText("'", with: "'\\''"))'" }
        let changed = env
            .filter { key, value in
                getenv(key).map { !String(cString: $0).utf8.elementsEqual(value.utf8) } ?? true || key == "PATH"
            }
            .map { quote("\($0.key)=\($0.value)") }
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let command = ([path] + args).map(quote)
        return "#!/bin/sh\nSTATUS=\(quote(status))\ntrap 'echo $? > \"$STATUS\"' EXIT\ntrap 'exit 1' HUP INT TERM\ncd \"$HOME\"\n"
            + "env -i HOME=\"$HOME\" USER=\"$USER\" LOGNAME=\"$LOGNAME\" SHELL=\"$SHELL\" TERM=\"$TERM\" "
            + "TMPDIR=\"$TMPDIR\" LANG=\"${LANG:-en_US.UTF-8}\" \(changed.joined(separator: " ")) \(command.joined(separator: " "))\n"
    }

    static func authArgs(_ kind: ProviderKind, logout: Bool) throws -> [String] {
        guard !kind.isByok else { throw EvaError("Use API settings for this provider.") }
        // Pi uses interactive /login and /logout commands inside its terminal.
        if kind == .pi { return [] }
        var args = Array(loginCommandForProvider(kind).splitWhitespace().dropFirst())
        guard args.last == "login" else { throw EvaError("Unsupported authentication command.") }
        if logout { args[args.count - 1] = "logout" }
        return args
    }
}
