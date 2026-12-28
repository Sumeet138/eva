import Foundation
import Testing
@testable import EvaCore

@Suite struct MemoryTests {
    @Test func savesUpdatesScratchpadAndRecallsAcrossLongMemory() throws {
        try withTempDir { dir in
            let store = MemoryStore(root: dir)

            try store.save(
                kind: "memory", key: "Message for Ahmad", content: "Tell Ahmad the build ships at 8 PM sharp.")
            try store.save(
                kind: "scratchpad", key: "Active Task", content: "Step 1: check Gmail, Step 2: reply to Ahmad")
            try store.save(kind: "scratchpad", key: "Active Task", content: "Step 2: reply to Ahmad on WhatsApp")
            store.appendSessionTurn(goal: "Open Gmail", summary: "Summarized 4 emails including NayaPay.")

            let scratch = try store.read("scratchpad.md", maxChars: 4000)
            #expect(scratch.contains("reply to Ahmad on WhatsApp"))
            #expect(!scratch.contains("Step 1: check Gmail"))

            let hits = try store.search("Ahmad build ships", maxHits: 5)
            #expect(!hits.isEmpty)
            #expect(hits.first?.file == "memory.md")
            #expect(hits.first?.snippet.contains("8 PM sharp") == true)

            let logHits = try store.search("NayaPay Gmail", maxHits: 5)
            #expect(logHits.contains { $0.file == "session-log.md" })

            let ctx = store.compactPromptContext(maxChars: 1400)
            #expect(ctx.contains("Active Task"))
            #expect(ctx.contains("Message for Ahmad"))
            #expect(ctx.contains("8 PM sharp"))
            #expect(ctx.contains("Open Gmail -> Summarized 4 emails"))

            // Verify recent-tabs working memory remembers URL -> non-brand tab titles!
            store.recordVisit(
                url: "https://web.whatsapp.com/", tabTitle: "WhatsApp", windowTitle: "Main: (170) WhatsApp",
                processName: "Dia.exe")
            store.recordVisit(
                url: "https://www.youtube.com/watch?v=12345", tabTitle: "(39) lofi music",
                windowTitle: "Main: (39) lofi music - YouTube", processName: "Dia.exe")
            store.recordVisit(url: nil, tabTitle: "Eva", windowTitle: "Eva", processName: "eva.exe")

            #expect(store.lookupRecentTabTitles("youtube").contains("(39) lofi music"))
            #expect(store.lookupRecentTabTitles("whatsapp").contains("WhatsApp"))

            let ctx2 = store.compactPromptContext(maxChars: 1600)
            #expect(ctx2.contains("[RECENT TABS & APPS"))
            #expect(ctx2.contains("web.whatsapp.com"))
            #expect(ctx2.contains("(39) lofi music"))
            #expect(!ctx2.contains("Eva"))

            // Verify clearAll wipes scratchpad, long-term memory, session log, notes, and recent tabs!
            try store.save(kind: "note", key: "Project Ideas", content: "Some saved topic note")
            #expect(try store.clearAll() >= 4)
            #expect(try store.search("Ahmad", maxHits: 5).isEmpty)
            #expect(store.recentVisits(maxAgeSecs: 3600, limit: 10).isEmpty)
            #expect(store.compactPromptContext(maxChars: 1600).trimmed().isEmpty)
        }
    }

    // MARK: Swift only

    @Test func readsStayInsideTheFolderAndKeepTheNewestText() throws {
        try withTempDir { dir in
            let store = MemoryStore(root: dir)
            #expect(throws: EvaError.self) { try store.read("../secrets.md", maxChars: 10) }
            #expect(throws: EvaError.self) { try store.read("/etc/hosts", maxChars: 10) }
            #expect(try store.read("Trip Plan", maxChars: 10) == "(notes/trip-plan.md does not exist yet)")
            try dir.file("memory.md").writeText("old\r\nnew")
            #expect(try store.read("memory", maxChars: 3) == "…(truncated older entries)\nnew")
        }
    }

    @Test func tabsFileFormat() throws {
        try withTempDir { dir in
            let store = MemoryStore(root: dir)
            let now = Int(Date().timeIntervalSince1970)
            try dir.file("recent-tabs.json").writeText("""
                [{"timestamp_epoch": \(now - 120), "url": "https://a.dev/x", "host": "a.dev", "tab_title": "Docs",
                  "window_title": "Docs", "process_name": "Safari"}]
                """)
            // The same tab seen without a URL keeps the one already known.
            store.recordVisit(url: nil, tabTitle: "docs", windowTitle: "Docs", processName: "safari")
            let visits = store.recentVisits(maxAgeSecs: 60, limit: 5)
            #expect(visits.count == 1)
            #expect(visits.first?.host == "a.dev")
            store.recordVisit(url: nil, tabTitle: "Notes", windowTitle: "Notes", processName: "Notes")
            let raw = try JSONValue(parsing: dir.file("recent-tabs.json").readText())
            #expect(raw[1]?.objectValue?.keys.contains("url") == false, "unset fields are left out")
        }
    }

    @Test func promptContextLeavesOutVisitsToExcludedApps() throws {
        withTempDir { dir in
            let store = MemoryStore(root: dir)
            store.recordVisit(url: nil, tabTitle: "Notes", windowTitle: "Notes", processName: "Notes")
            store.recordVisit(url: nil, tabTitle: "Personal Vault", windowTitle: "Personal Vault", processName: "1Password")
            #expect(store.compactPromptContext(maxChars: 999).contains("Personal Vault"))
            let filtered = store.compactPromptContext(maxChars: 999, excludedApps: defaultExcludedApps())
            #expect(filtered.contains("Notes") && !filtered.contains("Personal Vault"))
        }
    }
}
