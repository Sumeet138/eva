// Registers `eva mcp` in Claude Code, Codex, Antigravity, Cursor or OpenCode JSON MCP
// config files with UTF-8 BOM stripping and a `--dry-run` preview.
import Darwin
import EvaCore
import Foundation

public enum McpClient: CaseIterable, Sendable {
    case claude, codex, antigravity, cursor, openCode

    public static let all: [McpClient] = allCases

    public static func fromStrLoose(_ s: String) throws -> [McpClient] {
        let other = s.trimmed().asciiLowercased()
        switch other {
        case "all": return all
        case "claude", "claude-code": return [.claude]
        case "codex": return [.codex]
        case "antigravity", "agy": return [.antigravity]
        case "cursor": return [.cursor]
        case "opencode": return [.openCode]
        default:
            throw EvaError("Unknown client '\(other)'. Supported: claude, codex, antigravity, cursor, opencode, all")
        }
    }

    public var label: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .cursor: "Cursor"
        case .openCode: "OpenCode"
        }
    }

    public func configPath(in home: URL) -> URL {
        let relative = switch self {
        case .claude: ".claude.json"
        case .codex: ".codex/mcp.json"
        case .antigravity: ".gemini/antigravity/mcp_config.json"
        case .cursor: ".cursor/mcp.json"
        case .openCode: ".config/opencode/mcp.json"
        }
        return home.appending(path: relative, directoryHint: .notDirectory)
    }
}

/// Inserts or updates `mcpServers.eva` inside a client JSON config file (strips any UTF-8 BOM,
/// preserves all existing keys, writes atomically via temp file + rename). Returns the new document.
@discardableResult
public func upsertMcpConfig(_ path: URL, exePath: String, dryRun: Bool) throws -> String {
    var root = JSONValue.object([:])
    var directory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: path.path, isDirectory: &directory) && !directory.boolValue
    if exists {
        guard let data = try? Data(contentsOf: path), let raw = String(data: data, encoding: .utf8) else {
            throw EvaError("Could not read \(path.path)")
        }
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.drop { $0 == "\u{feff}" })).trimmed()
        if !cleaned.isEmpty {
            do { root = try JSONValue(parsing: cleaned) } catch {
                throw EvaError("Existing JSON in \(path.path) is malformed: \(error.localizedDescription)")
            }
        }
    }

    guard case .object(var object) = root else {
        throw EvaError("Config \(path.path) must contain a JSON object at top level")
    }
    guard case .object(var servers) = object["mcpServers"] ?? .object([:]) else {
        throw EvaError("'mcpServers' in \(path.path) is not a JSON object")
    }
    servers["eva"] = .object(["command": .string(exePath), "args": .array([.string("mcp")])])
    object["mcpServers"] = .object(servers)

    let formatted = JSONValue.object(object).prettyString
    if !dryRun {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = path.deletingPathExtension().path + ".\(getpid()).tmp"
        // These files can hold tokens, so the replacement keeps the permissions of the original.
        let mode = exists
            ? (try? FileManager.default.attributesOfItem(atPath: path.path))?[.posixPermissions] as? NSNumber : nil
        unlink(tmp)
        guard FileManager.default.createFile(
            atPath: tmp, contents: Data((formatted + "\n").utf8),
            attributes: mode.map { [.posixPermissions: $0] })
        else { throw EvaError("Could not write \(tmp)") }
        guard rename(tmp, path.path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(tmp)
            throw EvaError("Could not replace \(path.path): \(reason)")
        }
    }
    return formatted
}

/// `eva connect`. `home` and `exe` default to the current user and program.
public func runConnect(
    _ clientArg: String, dryRun: Bool, home: URL? = nil, exe: String? = nil,
    output: (String) -> Void = { print($0) }
) throws {
    guard let home = home ?? Paths.homeDir() else {
        throw EvaError("Could not determine home directory (USERPROFILE/HOME unset)")
    }
    guard let exe = exe ?? Bundle.main.executablePath else { throw EvaError("Could not locate eva") }
    for client in try McpClient.fromStrLoose(clientArg) {
        let configPath = client.configPath(in: home)
        let preview = try upsertMcpConfig(configPath, exePath: exe, dryRun: dryRun)
        if dryRun {
            output("[dry-run] Would register Eva MCP in \(client.label) (\(configPath.path)):\n\(preview)\n")
        } else {
            output("Connected \(client.label) → \(configPath.path) (command: \(exe) mcp)")
        }
    }
}
