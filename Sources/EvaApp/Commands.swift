// The command line: names, flags and defaults.
import EvaCore
import Foundation

struct RunOptions: Equatable {
    var goal: String
    var provider: ProviderKind?
    var model: String?
    var effort: ReasoningEffort?
    var noCursor = false
    /// Words added while the task runs, to try steering without a microphone.
    var steerAfter: String?
    var steerDelayMs: UInt64 = 1200
    var traceOut: String?
}

enum Command: Equatable {
    case gui(background: Bool)
    case run(RunOptions)
    case uiaDump(maxNodes: Int)
    case providers(discover: Bool)
    case testStt(wav: String?)
    case testMic(ms: UInt64)
    case netCheck
    case uiaHelper
    case connect(client: String, dryRun: Bool)
    case releaseKeygen(out: String)
    case signRelease(key: String, tag: String, file: String, out: String?)
    case notchDemo
    case setApiKey
    case testApi
    /// A command that is not available yet.
    case unavailable(String)
    case help
    case version

    static let helpText = """
        Eva \(evaVersion): a voice-driven computer-use agent for macOS

        Usage: eva [COMMAND]

        Commands:
          gui [--background]      Show the notch and the menu bar item (default).
                                  --background does not open the permission window
          run "<task>"            Run one task on this Mac and print its trace and timings
              --provider <id>       \(ProviderKind.all.map(\.id).joined(separator: ", "))
              --model <id>
              --effort <level>      low, medium, high or xhigh
              --no-cursor           Do not animate Eva's pointer
              --steer-after <text>  Add these words while the task runs
              --steer-delay-ms <n>  When to add them [default: 1200]
              --trace-out <file>    Also save the trace as Markdown
          uia-dump                Print what Eva reads from the front window
              --max-nodes <n>       [default: 60]
          providers [--discover]  List AI providers. --discover also asks them for their models
          net-check               Check the internet connection
          test-mic [--ms <n>]     Check the microphone [default: 1500]
          test-stt [--wav <file>] Check speech recognition, with a 16-bit PCM recording if given
          connect [CLIENT]        Register Eva's MCP server in claude, codex, antigravity, cursor,
              --dry-run           opencode or all [default: all]
          set-api-key             Save an Anthropic API key
          test-api                Check the saved Anthropic API key
          notch-demo              Show the notch with made-up data
          release-keygen --out <file>
                                  Make a release signing key
          sign-release --key <file> --tag <tag> --file <file> [--out <file>]
                                  Sign a release
          uia-helper              Internal: accessibility helper on stdin and stdout

        Options:
          -h, --help              Print this help
          -V, --version           Print the version

        Not available yet: \(unavailableNames.joined(separator: ", "))
        """

    static let unavailableNames = ["test-suite", "arena", "sandbox-window", "mcp", "snap"]

    /// `arguments` are without the program name.
    static func parse(_ arguments: [String]) throws -> Command {
        // Old versions of Finder pass a process number.
        let arguments = arguments.filter { !$0.startsWith("-psn_") }
        guard let name = arguments.first else { return .gui(background: false) }
        var args = Arguments(Array(arguments.dropFirst()))
        switch name {
        case "-h", "--help", "help": return .help
        case "-V", "--version": return .version
        case _ where unavailableNames.contains(name): return .unavailable(name)
        default: break
        }
        if args.wantsHelp { return .help }

        let command: Command
        switch name {
        case "gui": command = .gui(background: try args.flag("--background"))
        case "run":
            command = .run(RunOptions(
                goal: "",
                provider: try args.option("--provider").map { id in
                    guard let kind = ProviderKind.fromId(id) else {
                        throw EvaError("Unknown provider '\(id)'. Use one of: \(ProviderKind.all.map(\.id).joined(separator: ", "))")
                    }
                    return kind
                },
                model: try args.option("--model"),
                effort: try args.option("--effort").map { level in
                    guard let effort = ReasoningEffort.fromStrLoose(level) else {
                        throw EvaError("Unknown effort '\(level)'. Use low, medium, high or xhigh")
                    }
                    return effort
                },
                noCursor: try args.flag("--no-cursor"),
                steerAfter: try args.option("--steer-after"),
                steerDelayMs: try args.number("--steer-delay-ms", default: 1200),
                traceOut: try args.option("--trace-out")))
        case "uia-dump":
            command = .uiaDump(maxNodes: try args.number("--max-nodes", default: 60))
        case "providers": command = .providers(discover: try args.flag("--discover"))
        case "test-stt": command = .testStt(wav: try args.option("--wav"))
        case "test-mic": command = .testMic(ms: try args.number("--ms", default: 1500))
        case "net-check": command = .netCheck
        case "uia-helper": command = .uiaHelper
        case "connect": command = .connect(client: "all", dryRun: try args.flag("--dry-run"))
        case "release-keygen": command = .releaseKeygen(out: try args.required("--out"))
        case "sign-release":
            command = .signRelease(
                key: try args.required("--key"), tag: try args.required("--tag"), file: try args.required("--file"),
                out: try args.option("--out"))
        case "notch-demo": command = .notchDemo
        case "set-api-key": command = .setApiKey
        case "test-api": command = .testApi
        default: throw EvaError("Unknown command '\(name)'")
        }

        // What is left are values without a flag.
        switch command {
        case .run(var options):
            guard let goal = try args.positional(), !goal.trimmed().isEmpty else {
                throw EvaError("Say what to do: eva run \"<task>\"")
            }
            options.goal = goal
            try args.finish(hint: "Put the whole task in quotes.")
            return .run(options)
        case .connect(_, let dryRun):
            let client = try args.positional() ?? "all"
            try args.finish()
            return .connect(client: client, dryRun: dryRun)
        default:
            try args.finish()
            return command
        }
    }
}

/// Takes flags and options out of a command's arguments, in any order. `--name=value` works too, and
/// everything after `--` is a plain value.
private struct Arguments {
    private var rest: [String]
    private var plain: [String] = []

    init(_ all: [String]) {
        let end = all.firstIndex(of: "--") ?? all.endIndex
        rest = Array(all[..<end])
        plain = Array(all[end...].dropFirst())
    }

    var wantsHelp: Bool { rest.contains("--help") || rest.contains("-h") }

    mutating func flag(_ name: String) throws -> Bool {
        guard let i = rest.firstIndex(of: name) else { return false }
        rest.remove(at: i)
        return true
    }

    mutating func option(_ name: String) throws -> String? {
        guard let i = rest.firstIndex(where: { $0 == name || $0.startsWith(name + "=") }) else { return nil }
        let value: String
        if let inline = rest[i].strippingPrefix(name + "=") {
            value = String(inline)
            rest.remove(at: i)
        } else {
            guard i + 1 < rest.count, !rest[i + 1].startsWith("--") else { throw EvaError("\(name) needs a value") }
            value = rest[i + 1]
            rest.removeSubrange(i...(i + 1))
        }
        if rest.contains(where: { $0 == name || $0.startsWith(name + "=") }) {
            throw EvaError("\(name) was given more than once")
        }
        return value
    }

    mutating func required(_ name: String) throws -> String {
        guard let value = try option(name) else { throw EvaError("\(name) is required") }
        return value
    }

    mutating func number<N: FixedWidthInteger>(_ name: String, default fallback: N) throws -> N {
        guard let text = try option(name) else { return fallback }
        guard let number = N(text), number >= 0 else { throw EvaError("\(name) needs a whole number, not '\(text)'") }
        return number
    }

    mutating func positional() throws -> String? {
        if let unknown = rest.first(where: { $0.startsWith("-") }) { throw EvaError("Unknown option '\(unknown)'") }
        if !rest.isEmpty { return rest.removeFirst() }
        return plain.isEmpty ? nil : plain.removeFirst()
    }

    func finish(hint: String? = nil) throws {
        guard let extra = rest.first ?? plain.first else { return }
        throw EvaError((["Unexpected argument '\(extra)'."] + [hint].compactMap { $0 }).joined(separator: " "))
    }
}
