import EvaCore
import Foundation

public struct InstalledApp: Codable, Equatable, Sendable {
    public var name: String
    public var launchTarget: String
    public var source: String

    public init(name: String, launchTarget: String, source: String) {
        self.name = name
        self.launchTarget = launchTarget
        self.source = source
    }

    private enum CodingKeys: String, CodingKey { case name, launchTarget = "launch_target", source }
}

public struct FileEntry: Codable, Equatable, Sendable {
    public var name: String
    public var path: String
    public var isDir: Bool
    public var sizeBytes: UInt64
    public var modifiedSecs: UInt64

    public init(name: String, path: String, isDir: Bool, sizeBytes: UInt64, modifiedSecs: UInt64 = 0) {
        self.name = name
        self.path = path
        self.isDir = isDir
        self.sizeBytes = sizeBytes
        self.modifiedSecs = modifiedSecs
    }

    private enum CodingKeys: String, CodingKey {
        case name, path, isDir = "is_dir", sizeBytes = "size_bytes", modifiedSecs = "modified_secs"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        isDir = try c.decode(Bool.self, forKey: .isDir)
        sizeBytes = try c.decode(UInt64.self, forKey: .sizeBytes)
        modifiedSecs = try c.decodeIfPresent(UInt64.self, forKey: .modifiedSecs) ?? 0
    }
}

private func bytesBefore(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }

/// Where a name that is both a website and an installed app opens.
public struct LaunchPreference: Equatable, Sendable {
    /// The installed app wins unless `byName` says "web".
    public var desktopFirst: Bool
    /// Lowercase name without spaces -> "app" or "web".
    public var byName: [String: String]

    public init(desktopFirst: Bool = false, byName: [String: String] = [:]) {
        self.desktopFirst = desktopFirst
        self.byName = Dictionary(byName.map { (compactName($0.key), $0.value.asciiLowercased()) }) { first, _ in first }
    }

    /// True when `name` should open as an installed app, if there is one.
    public func wantsApp(_ name: String) -> Bool {
        switch byName[compactName(name)] {
        case "app": return true
        case "web": return false
        default: return desktopFirst
        }
    }
}

/// "Whats App" and "whatsapp" are the same name.
public func compactName(_ name: String) -> String {
    String(name.asciiLowercased().unicodeScalars.filter { !$0.properties.isWhitespace })
}

/// Fast in-memory catalog of installed apps.
public final class AppCatalog: @unchecked Sendable {
    private let lock = NSLock()
    private var apps: [InstalledApp] = []
    private var preference = LaunchPreference()
    /// Runs `/usr/bin/open`. Tests replace it.
    var launcher: (String, String?) throws -> Void = shellExecute

    public init() {}

    /// A catalog of exactly these apps, for tests.
    public init(apps: [InstalledApp]) { self.apps = apps }

    public static func newIndexed() -> AppCatalog {
        let catalog = AppCatalog()
        catalog.refreshFast()
        return catalog
    }

    public func refreshFast() {
        var map: [String: InstalledApp] = [:]
        for (name, target) in builtins {
            map[name.asciiLowercased()] = InstalledApp(name: name, launchTarget: target, source: "builtin")
        }
        scanInstalled(&map)
        let list = map.values.sorted { bytesBefore($0.name.asciiLowercased(), $1.name.asciiLowercased()) }
        lock.withLock { apps = list }
    }

    public var launchPreference: LaunchPreference {
        get { lock.withLock { preference } }
        set { lock.withLock { preference = newValue } }
    }

    /// The installed app whose whole name is `name`, ignoring case and spaces. "YouTube Music" is not "youtube".
    public func exact(_ name: String) -> InstalledApp? {
        let wanted = compactName(name)
        return lock.withLock { apps }.first { compactName($0.name) == wanted }
    }

    public func search(_ query: String?, _ limit: Int) -> [InstalledApp] {
        let apps = lock.withLock { self.apps }
        guard let q = query?.trimmed().asciiLowercased(), !q.isEmpty else { return Array(apps.prefix(limit)) }
        let scored: [(score: Int, app: InstalledApp)] = apps.compactMap { app in
            let name = app.name.asciiLowercased()
            let score: Int
            if name == q { score = 100 }
            else if name.startsWith(q) { score = 80 }
            else if name.containsText(q) { score = 60 }
            else if app.launchTarget.asciiLowercased().containsText(q) { score = 40 }
            else { return nil }
            return (score, app)
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : bytesBefore($0.app.name, $1.app.name) }
            .prefix(limit)
            .map(\.app)
    }

    /// Resolves a friendly app name ("spotify", "vs code", "calc", "chrome") and launches it.
    public func launchApp(_ appQuery: String, _ args: String?) throws -> String {
        let q = appQuery.trimmed()
        if q.isEmpty { throw EvaError("app name is empty") }
        if isSelfAppName(q) {
            throw EvaError("Eva is already running as your overlay agent; do not launch or focus Eva's own window")
        }

        // Direct path or URI?
        if FileManager.default.fileExists(atPath: q) || q.containsText("://") || q.startsWith("ms-") || q.startsWith("shell:") {
            try launcher(q, args)
            return "Launched '\(q)'"
        }

        // Friendly aliases
        if let target = appAlias(q.asciiLowercased()), (try? launcher(target, args)) != nil {
            return "Launched '\(q)' via \(target)"
        }

        // Fuzzy lookup in the indexed catalog
        if let best = search(q, 1).first {
            try launcher(best.launchTarget, args)
            return "Launched '\(best.name)' (\(best.launchTarget))"
        }

        // Final fallback: let `open -a` resolve the name.
        try launcher(q, args)
        return "Launched '\(q)'"
    }

    public static func openUrl(_ url: String) throws -> String {
        let trimmed = url.trimmed()
        let normalized = trimmed.containsText("://") || trimmed.startsWith("mailto:") || trimmed.startsWith("ms-")
            ? trimmed : "https://\(trimmed)"
        try shellExecute(normalized, nil)
        return "Opened URL \(normalized)"
    }

    /// Opens `url` in a fresh private browser window.
    public static func openUrlIncognito(_ url: String) throws -> String {
        let trimmed = url.trimmed()
        let normalized = trimmed.containsText("://") ? trimmed : "https://\(trimmed)"
        if let label = try openPrivate(normalized) {
            return "Opened \(normalized) in \(label)"
        }
        return try openUrl(normalized)
    }

    public static func resolveKnownPath(_ raw: String) -> String {
        let trimmed = String(raw.trimmed().trimmingScalars { $0 == "\"" })
        let profile = homePath()
        func under(_ child: String) -> String {
            if child.startsWith("/") { return child }
            return (profile.endsWith("/") ? profile : profile + "/") + child
        }
        switch trimmed.asciiLowercased() {
        case "", "~", "home", "user": return profile
        case "desktop": return under("Desktop")
        case "downloads": return under("Downloads")
        case "documents", "docs": return under("Documents")
        case "pictures", "photos": return under("Pictures")
        case "videos": return under("Videos")
        case "music": return under("Music")
        default: break
        }
        if let rest = trimmed.strippingPrefix("~/") ?? trimmed.strippingPrefix("~\\") {
            return under(String(rest))
        }
        let env = ProcessInfo.processInfo.environment
        return trimmed
            .replacingText("%USERPROFILE%", with: profile)
            .replacingText("%APPDATA%", with: env["APPDATA"] ?? "")
            .replacingText("%LOCALAPPDATA%", with: env["LOCALAPPDATA"] ?? "")
    }

    public static func openPath(_ rawPath: String) throws -> String {
        let resolved = resolveKnownPath(rawPath)
        if !FileManager.default.fileExists(atPath: resolved) {
            throw EvaError("path does not exist: \(resolved)")
        }
        try shellExecute(resolved, nil)
        return "Opened path \(resolved)"
    }

    public static func listFiles(_ rawPath: String?, _ query: String?, _ maxResults: Int) throws -> (root: String, entries: [FileEntry]) {
        let newest = rawPath?.trimmed().equalsIgnoringASCIICase("downloads") ?? false
        return try listFilesSorted(rawPath, query, maxResults, newest)
    }

    public static func listFilesSorted(
        _ rawPath: String?, _ query: String?, _ maxResults: Int, _ sortNewest: Bool
    ) throws -> (root: String, entries: [FileEntry]) {
        let root = resolveKnownPath(rawPath ?? "Desktop")
        if !FileManager.default.fileExists(atPath: root) { throw EvaError("directory not found: \(root)") }
        var q = query?.trimmed().asciiLowercased()
        if q?.isEmpty == true { q = nil }
        var entries: [FileEntry] = []
        let maxDepth = q != nil ? 3 : 1
        let cap = min(max(maxResults, 1), 80)
        // Scan up to 240 candidates before sorting by time so the newest file is not missed.
        collectFiles(root, 0, maxDepth, q, sortNewest ? max(cap, 240) : cap, &entries)
        func byName(_ a: FileEntry, _ b: FileEntry) -> Bool { bytesBefore(a.name.asciiLowercased(), b.name.asciiLowercased()) }
        if sortNewest {
            entries.sort { $0.modifiedSecs != $1.modifiedSecs ? $0.modifiedSecs > $1.modifiedSecs : byName($0, $1) }
        } else {
            entries.sort { $0.isDir != $1.isDir ? $0.isDir : byName($0, $1) }
        }
        return (root, Array(entries.prefix(cap)))
    }

    public static func readFilePreview(_ rawPath: String, _ maxChars: Int) throws -> String {
        let resolved = resolveKnownPath(rawPath)
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: resolved))
        } catch {
            throw EvaError("failed to read \(resolved): \(error.localizedDescription)")
        }
        let text = String(decoding: data, as: UTF8.self)
        let limit = min(max(maxChars, 100), 4000)
        return text.scalarCount <= limit ? text : "\(text.scalarPrefix(limit))\n... [truncated]"
    }
}

func homePath() -> String {
    var path = Paths.homeDir()?.path(percentEncoded: false) ?? NSTemporaryDirectory()
    while path.utf8.count > 1 && path.endsWith("/") { path.removeLast() }
    return path
}

func isSelfAppName(_ name: String) -> Bool {
    let low = name.trimmed().asciiLowercased()
    let compact = String(String.UnicodeScalarView(low.unicodeScalars.filter {
        ("a"..."z").contains($0) || ("0"..."9").contains($0)
    }))
    return compact == "eva" || compact == "evaexe" || compact == "evacomputer"
}

private func collectFiles(_ dir: String, _ depth: Int, _ maxDepth: Int, _ query: String?, _ limit: Int, _ out: inout [FileEntry]) {
    if depth >= maxDepth || out.count >= limit { return }
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
    for name in names {
        if out.count >= limit { break }
        if name.startsWith(".") || name.equalsIgnoringASCIICase("node_modules") || name.equalsIgnoringASCIICase("target") {
            continue
        }
        let path = (dir.endsWith("/") ? dir : dir + "/") + name
        // Does not follow symlinks.
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let isDir = attributes?[.type] as? FileAttributeType == .typeDirectory
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes?[.modificationDate] as? Date).map { UInt64(max($0.timeIntervalSince1970, 0)) } ?? 0
        if query.map({ name.asciiLowercased().containsText($0) }) ?? true {
            out.append(FileEntry(name: name, path: path, isDir: isDir, sizeBytes: size, modifiedSecs: modified))
        }
        if isDir && depth + 1 < maxDepth {
            collectFiles(path, depth + 1, maxDepth, query, limit, &out)
        }
    }
}
