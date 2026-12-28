import Foundation

public struct MemoryHit: Equatable, Sendable {
    public var file: String
    public var heading: String
    public var snippet: String
    public var score: Int

    public init(file: String, heading: String, snippet: String, score: Int) {
        self.file = file
        self.heading = heading
        self.snippet = snippet
        self.score = score
    }
}

/// Compact working-memory entry tracking a browser tab, URL, or desktop window recently visited
/// by the user or agent so `"go back to <site/app>"` and 5–30 minute recall never lose track of open tabs.
public struct RecentVisit: Codable, Equatable, Sendable {
    public var timestampEpoch: Int64
    public var url: String?
    public var host: String?
    public var tabTitle: String
    public var windowTitle: String
    public var processName: String

    public init(
        timestampEpoch: Int64, url: String? = nil, host: String? = nil, tabTitle: String, windowTitle: String,
        processName: String
    ) {
        self.timestampEpoch = timestampEpoch
        self.url = url
        self.host = host
        self.tabTitle = tabTitle
        self.windowTitle = windowTitle
        self.processName = processName
    }

    enum CodingKeys: String, CodingKey {
        case timestampEpoch = "timestamp_epoch"
        case url, host
        case tabTitle = "tab_title"
        case windowTitle = "window_title"
        case processName = "process_name"
    }
}

/// Persistent human-readable Markdown memory & scratchpad store.
///
/// Maintains:
/// - `scratchpad.md`: active working context, pending messages/drafts, multi-task state (deduplicated by heading)
/// - `memory.md`: durable timestamped long-term facts, drafts, people, preferences (searchable across 1M+ tokens)
/// - `session-log.md`: automatic rolling log of every completed turn so nothing is ever lost after diversions
/// - `recent-tabs.json`: browser tabs and windows visited in the last hours
/// - `notes/<topic>.md`: optional topic-specific markdown files
public struct MemoryStore: Sendable {
    public let root: URL

    /// The user's own memory folder.
    public init() {
        self.init(root: AppConfig.configPath().deletingLastPathComponent()
            .appending(path: "memory", directoryHint: .isDirectory))
    }

    /// `in_dir`
    public init(root: URL) {
        self.root = root
        try? ensureInitialized()
    }

    private func ensureInitialized() throws {
        do {
            try root.appending(path: "notes").createDirectories()
        } catch {
            throw EvaError("failed to create memory dir \(root.path): \(error.localizedDescription)")
        }
        for (name, header) in [
            ("scratchpad.md", "# Eva Working Scratchpad\n\nActive tasks, drafts, and mid-task context.\n"),
            ("memory.md", "# Eva Long-Term Memory\n\nSaved facts, messages, people, and notes across sessions.\n"),
        ] {
            let path = root.file(name)
            if !FileManager.default.fileExists(atPath: path.path) { try path.writeText(header) }
        }
    }

    /// Clears all saved memory (`scratchpad.md`, `memory.md`, `session-log.md`,
    /// `recent-tabs.json`, and all topic notes in `notes/`) and re-initializes clean headers.
    /// Returns how many files were removed.
    @discardableResult
    public func clearAll() throws -> Int {
        let own = ["scratchpad.md", "memory.md", "session-log.md", "recent-tabs.json"].map(root.file)
        let notes = root.appending(path: "notes").entries() ?? []
        let cleared = (own + notes).filter { $0.isFile && unlink($0.path) == 0 }.count
        try ensureInitialized()
        return cleared
    }

    /// Saves or updates a Markdown entry in `scratchpad.md`, `memory.md`, or `notes/<key>.md`.
    @discardableResult
    public func save(kind: String, key: String, content: String) throws -> String {
        try ensureInitialized()
        let key = key.trimmed()
        let content = content.trimmed()
        guard !key.isEmpty, !content.isEmpty else {
            throw EvaError("memory_save requires non-empty 'key' and 'content'")
        }
        let stamp = localStamp("%Y-%m-%d %H:%M")
        let entry = "\n## [\(stamp)] \(key)\n\(content)\n\n"
        switch kind.trimmed().asciiLowercased() {
        case "scratchpad", "scratch", "task":
            let path = root.file("scratchpad.md")
            let existing = (try? path.readText()) ?? ""
            try path.writeText(upsertMarkdownSection(existing, key: key, body: "_Updated \(stamp)_\n\(content)"))
            return "Saved '\(key)' to scratchpad.md"
        case "note", "topic":
            let rel = "notes/\(sanitizeSlug(key)).md"
            try append(entry, to: root.file(rel))
            return "Saved '\(key)' to \(rel)"
        default:
            try append(entry, to: root.file("memory.md"))
            return "Saved '\(key)' to memory.md"
        }
    }

    private func append(_ text: String, to path: URL) throws {
        let fd = open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw EvaError("failed to open \(path.path): \(String(cString: strerror(errno)))") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Data(text.utf8))
    }

    /// Appends a compact one-line turn checkpoint to `session-log.md` for long-horizon recall.
    public func appendSessionTurn(goal: String, summary: String) {
        let goal = goal.trimmed().replacingText("\n", with: " ")
        let summary = summary.trimmed().replacingText("\n", with: " ")
        if goal.isEmpty || summary.isEmpty { return }
        try? ensureInitialized()
        let stamp = localStamp("%Y-%m-%d %H:%M:%S")
        try? append("- [\(stamp)] **Goal**: \(goal) | **Result**: \(summary)\n", to: root.file("session-log.md"))
    }

    /// Reads one of the memory markdown files (`scratchpad.md`, `memory.md`, `session-log.md`, or `notes/<name>.md`).
    public func read(_ file: String, maxChars: Int) throws -> String {
        try ensureInitialized()
        let clean = file.trimmed().replacingText("\\", with: "/")
        if clean.containsText("..") || clean.startsWith("/") {
            throw EvaError("invalid memory file path '\(file)'")
        }
        let rel: String
        switch clean.asciiLowercased() {
        case "", "scratchpad": rel = "scratchpad.md"
        case "memory": rel = "memory.md"
        case "session-log", "log": rel = "session-log.md"
        default: rel = clean.endsWith(".md") ? clean : "notes/\(sanitizeSlug(clean)).md"
        }
        let path = root.file(rel)
        guard path.isFile else { return "(\(rel) does not exist yet)" }
        let raw = try path.readText()
        // Keep the newest tail (most recent entries!) when truncating
        return raw.scalarCount <= maxChars ? raw : "…(truncated older entries)\n\(raw.scalarSuffix(maxChars))"
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "from", "what", "was", "were", "did",
    ]

    /// Fast full-text keyword search across ALL `.md` files in `memory/` (including `notes/*.md`).
    public func search(_ query: String, maxHits: Int) throws -> [MemoryHit] {
        try ensureInitialized()
        let q = query.trimmed().asciiLowercased()
        let terms = q.unicodeScalars.split { !$0.isAlphanumeric }.map { String($0) }
            .filter { $0.utf8.count >= 2 && !Self.stopWords.contains($0) }
        if terms.isEmpty { return [] }

        var files = ["scratchpad.md", "memory.md", "session-log.md"]
        for note in root.appending(path: "notes").entries() ?? [] where note.pathExtension == "md" {
            files.append("notes/\(note.lastPathComponent)")
        }

        var hits: [MemoryHit] = []
        for rel in files {
            guard let content = try? root.file(rel).readText() else { continue }
            let blocks = splitMarkdownBlocks(content)
            for (index, block) in blocks.enumerated() {
                let combined = "\(block.heading)\n\(block.body)"
                let low = combined.asciiLowercased()
                var score = terms.filter { low.containsText($0) }.count * 10
                if score == 0 { continue }
                if low.containsText(q) { score += 25 }
                // Slight recency preference for newer entries in append-only files
                score += index * 3 / blocks.count
                hits.append(MemoryHit(
                    file: rel, heading: block.heading, snippet: combined.trimmed().scalarPrefix(360), score: score))
            }
        }
        // Equal scores keep file order.
        return hits.enumerated()
            .sorted { ($1.element.score, $0.offset) < ($0.element.score, $1.offset) }
            .prefix(max(maxHits, 1)).map(\.element)
    }

    /// Records a visited browser tab, URL, or desktop window into `recent-tabs.json`
    /// so returning to a tab/app 5–30 minutes later resolves its exact live tab title instantly.
    public func recordVisit(url: String?, tabTitle: String, windowTitle: String, processName: String) {
        let process = processName.trimmed()
        let window = windowTitle.trimmed()
        let tab = tabTitle.trimmed()
        if ["eva.exe", "eva"].contains(process.asciiLowercased()) || window.equalsIgnoringASCIICase("eva")
            || (tab.isEmpty && window.isEmpty && url == nil) {
            return
        }
        try? ensureInitialized()
        let now = epochNow()
        var url = url?.trimmed()
        if let u = url, u.isEmpty || !u.containsText(".") && !u.containsText("://") { url = nil }
        var host = url.flatMap(extractUrlHost)
        let title = tab.isEmpty ? stripBrowserSpacePrefix(window) : tab
        if title.equalsIgnoringASCIICase("New Tab") && host == nil { return }

        // Prune stale visits older than 6 hours
        var visits = loadRecentVisits().filter { now - $0.timestampEpoch <= 6 * 3600 }
        let same = visits.firstIndex { v in
            let sameTitle = v.tabTitle.equalsIgnoringASCIICase(title)
            return (host != nil && v.host == host && sameTitle)
                || (!title.isEmpty && sameTitle && v.processName.equalsIgnoringASCIICase(process))
                || (url != nil && v.url == url)
        }
        if let same {
            let old = visits.remove(at: same)
            url = url ?? old.url
            host = host ?? old.host
        }
        visits.append(RecentVisit(
            timestampEpoch: now, url: url, host: host, tabTitle: title, windowTitle: window, processName: process))
        if let json = try? visits.suffix(30).map({ $0 }).prettyJSON() {
            try? root.file("recent-tabs.json").writeText(json)
        }
    }

    private func loadRecentVisits() -> [RecentVisit] {
        guard let data = try? Data(contentsOf: root.file("recent-tabs.json")) else { return [] }
        return (try? JSONDecoder().decode([RecentVisit].self, from: data)) ?? []
    }

    /// Returns recent visited tabs/windows within `maxAgeSecs`, newest first.
    public func recentVisits(maxAgeSecs: Int64, limit: Int) -> [RecentVisit] {
        let now = epochNow()
        return Array(loadRecentVisits().reversed().filter { now - $0.timestampEpoch <= maxAgeSecs }.prefix(limit))
    }

    /// Looks up recently observed tab titles matching a site name, domain, or keyword
    /// (e.g. `"youtube"` -> `["(39) lofi music"]`, `"github"` -> `["Sumeet138/eva..."]`),
    /// newest first, so `switch_tab` finds existing tabs even when the tab title omits the brand name!
    public func lookupRecentTabTitles(_ query: String) -> [String] {
        let q = query.trimmed().asciiLowercased()
        if q.utf8.count < 2 { return [] }
        let terms = expandSiteAliases(q)
        var titles: [String] = []
        for visit in recentVisits(maxAgeSecs: 6 * 3600, limit: 30) {
            let haystack = "\(visit.url ?? "") \(visit.host ?? "") \(visit.tabTitle) \(visit.windowTitle)"
                .asciiLowercased()
            guard terms.contains(where: { haystack.containsText($0) }) else { continue }
            for title in [visit.tabTitle, stripBrowserSpacePrefix(visit.windowTitle)]
            where !title.isEmpty && !titles.contains(where: { $0.equalsIgnoringASCIICase(title) }) {
                titles.append(title)
            }
        }
        return titles
    }

    /// Returns a compact, high-signal summary of working scratchpad, saved memory facts (with values!),
    /// recently visited tabs/apps, and recent session turns (last 30 minutes) for prompt injection.
    public func compactPromptContext(maxChars: Int) -> String { compactPromptContext(maxChars: maxChars, excludedApps: []) }

    /// Leaves out visits to `excludedApps`, which may be older than the setting.
    public func compactPromptContext(maxChars: Int, excludedApps: [String]) -> String {
        var out = ""
        let now = epochNow()

        func section(_ file: String, _ title: String, bodyChars: Int, keep: (String) -> Bool) {
            guard let text = try? root.file(file).readText() else { return }
            let lines = splitMarkdownBlocks(text)
                .filter { keep($0.heading) && !$0.body.trimmed().isEmpty }
                .suffix(4)
                .map { block in
                    let heading = block.heading.trimmingScalarsStart { $0 == "#" }.trimmed()
                    let body = block.body.trimmed().replacingText("\n", with: " ").scalarPrefix(bodyChars)
                    return "- \(heading): \(body)"
                }
            if !lines.isEmpty { out += "\(title):\n\(lines.joined(separator: "\n"))\n" }
        }
        section("scratchpad.md", "[SCRATCHPAD (scratchpad.md)]", bodyChars: 150) { !$0.startsWith("# Eva") }
        section(
            "memory.md", "[SAVED MEMORY (memory.md — use memory_search for older entries)]", bodyChars: 120
        ) { $0.startsWith("## ") }

        let visits = recentVisits(maxAgeSecs: 30 * 60, limit: excludedApps.isEmpty ? 6 : 64).filter { v in
            ![v.tabTitle, v.windowTitle].contains {
                isExcludedApp(excludedApps, processName: v.processName, windowTitle: $0)
            }
        }
        let tabs = visits.prefix(6).map { v in
            "\"\(v.tabTitle.scalarPrefix(36))\" (\(v.host ?? v.processName), \(formatRelativeAge(now - v.timestampEpoch)))"
        }
        if !tabs.isEmpty {
            out += "[RECENT TABS & APPS (last 30m — prefer switch_tab over opening duplicate tabs)]: "
            out += tabs.joined(separator: " | ") + "\n"
        }

        if let log = try? root.file("session-log.md").readText() {
            var turns: [String] = []
            for line in log.textLines().reversed() where line.startsWith("- [") {
                guard let age = parseSessionLogAgeSecs(line, now: now), age <= 30 * 60 else { continue }
                let compact = (line.splitOnce("] ")?.1 ?? line[...])
                    .replacingText("**Goal**: ", with: "")
                    .replacingText(" | **Result**: ", with: " -> ")
                    .scalarPrefix(120)
                turns.append("- [\(formatRelativeAge(age))] \(compact)")
                if turns.count == 5 { break }
            }
            if !turns.isEmpty {
                out += "[RECENT SESSION MEMORY (last 30m)]:\n\(turns.reversed().joined(separator: "\n"))\n"
            }
        }
        return out.scalarPrefix(maxChars)
    }
}

private func epochNow() -> Int64 { Int64(time(nil)) }

private func localStamp(_ format: String) -> String {
    var now = time(nil)
    var parts = tm()
    localtime_r(&now, &parts)
    var buffer = [CChar](repeating: 0, count: 64)
    strftime(&buffer, buffer.count, format, &parts)
    return String(cString: buffer)
}

private func extractUrlHost(_ url: String) -> String? {
    let afterScheme = url.splitOnce("://")?.1 ?? url[...]
    let hostPort = afterScheme.unicodeScalars.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
    let afterUser = String(hostPort).trimmed().unicodeScalars
        .split(separator: "@", omittingEmptySubsequences: false).last.map { String($0) } ?? ""
    var host = String(afterUser.unicodeScalars.prefix { $0 != ":" }).trimmed()[...]
    while let rest = host.strippingPrefix("www.") { host = rest }
    return host.containsText(".") ? host.asciiLowercased() : nil
}

private func stripBrowserSpacePrefix(_ title: String) -> String {
    let t = title.trimmed()
    // Dia / Arc prefix window titles with the Space name, e.g. "Main: (170) WhatsApp"
    if let (prefix, rest) = t.splitOnce(": "), prefix.utf8.count <= 20, !prefix.containsText("http") {
        let rest = rest.trimmed()
        if !rest.isEmpty { return rest }
    }
    return t
}

private func expandSiteAliases(_ q: String) -> [String] {
    let extras: [String] = switch q {
    case "whatsapp", "whats app": ["web.whatsapp.com", "whatsapp"]
    case "youtube", "you tube", "yt": ["youtube.com", "youtu.be", "youtube"]
    case "gmail", "google mail", "email", "mail": ["mail.google.com", "gmail", "inbox"]
    case "docs", "google docs", "google doc": ["docs.google.com", "google docs"]
    case "sheets", "google sheets": ["sheets.google.com", "google sheets"]
    case "slides", "google slides": ["slides.google.com", "google slides"]
    case "drive", "google drive": ["drive.google.com", "google drive"]
    case "calendar", "google calendar": ["calendar.google.com", "google calendar"]
    case "x", "twitter": ["x.com", "twitter.com", "/ x"]
    case "github", "git hub": ["github.com", "github"]
    case "excalidraw": ["excalidraw.com", "excalidraw"]
    case "linkedin", "linked in": ["linkedin.com", "linkedin"]
    case "chess", "chess.com": ["chess.com", "chess"]
    case "krillion", "krillian": ["krillion.io", "krillion"]
    case "chatgpt", "chat gpt": ["chatgpt.com", "chatgpt"]
    case "claude": ["claude.ai", "claude"]
    case "gemini": ["gemini.google.com", "gemini"]
    case "notion": ["notion.so", "notion"]
    case "figma": ["figma.com", "figma"]
    case "reddit": ["reddit.com", "reddit"]
    case "netflix": ["netflix.com", "netflix"]
    default: []
    }
    return [q] + extras.filter { $0 != q }
}

private func formatRelativeAge(_ secs: Int64) -> String {
    if secs < 60 { return "just now" }
    return secs < 3600 ? "\(secs / 60)m ago" : "\(secs / 3600)h ago"
}

private func parseSessionLogAgeSecs(_ line: String, now: Int64) -> Int64? {
    guard let stamp = line.strippingPrefix("- [")?.splitOnce("]")?.0.trimmed(),
          let m = stamp.wholeMatch(of: #/(\d{4})-(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{1,2}):(\d{1,2})/#)?.output,
          let year = Int32(m.1), let month = Int32(m.2), let day = Int32(m.3),
          let hour = Int32(m.4), let minute = Int32(m.5), let second = Int32(m.6) else { return nil }
    // Local times that do not exist or happen twice (daylight saving changes) have no single age.
    let candidates = Set([Int32(0), 1].compactMap { dst -> Int? in
        var t = tm()
        (t.tm_year, t.tm_mon, t.tm_mday) = (year - 1900, month - 1, day)
        (t.tm_hour, t.tm_min, t.tm_sec, t.tm_isdst) = (hour, minute, second, dst)
        let epoch = mktime(&t)
        let same = t.tm_year == year - 1900 && t.tm_mon == month - 1 && t.tm_mday == day
            && t.tm_hour == hour && t.tm_min == minute && t.tm_sec == second
        return same && epoch != -1 ? epoch : nil
    })
    return candidates.count == 1 ? now - Int64(candidates.first!) : nil
}

private func sanitizeSlug(_ raw: String) -> String {
    let slug = String(String.UnicodeScalarView(raw.unicodeScalars.map { c in
        c.isASCII && c.isAlphanumeric ? c : "-"
    })).asciiLowercased().trimmingScalars { $0 == "-" }
    return slug.isEmpty ? "note" : slug.scalarPrefix(48)
}

private func upsertMarkdownSection(_ existing: String, key: String, body: String) -> String {
    let header = "## \(key)"
    var out: [String] = []
    var replaced = false
    var skipping = false
    for line in existing.textLines() {
        if line.startsWith("## ") {
            skipping = line.trimmed().equalsIgnoringASCIICase(header)
            if skipping {
                out += [header, body, ""]
                replaced = true
            }
        }
        if !skipping { out.append(line) }
    }
    if !replaced {
        if out.last.map({ $0.trimmed().isEmpty }) != true { out.append("") }
        out += [header, body, ""]
    }
    return out.joined(separator: "\n")
}

private func splitMarkdownBlocks(_ content: String) -> [(heading: String, body: String)] {
    var blocks: [(heading: String, body: String)] = []
    var heading = ""
    var body = ""
    func flush() {
        if !heading.isEmpty || !body.trimmed().isEmpty { blocks.append((heading, body)) }
    }
    for line in content.textLines() {
        if line.startsWith("# ") || line.startsWith("## ") || line.startsWith("### ") {
            flush()
            heading = line.trimmed()
            body = ""
        } else if line.startsWith("- [") {
            // Session log lines are each their own searchable unit
            if !heading.isEmpty || !body.trimmed().isEmpty {
                flush()
                heading = ""
                body = ""
            }
            blocks.append(("session-log", line))
        } else {
            body += line + "\n"
        }
    }
    flush()
    return blocks
}
