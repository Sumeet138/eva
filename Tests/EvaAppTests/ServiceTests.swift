import EvaCore
import Foundation
import Testing
@testable import EvaApp

// MARK: Startup

@Test func formatsQuotedBackgroundStartupCommand() {
    let cmd = startupCommand(#"C:\Users\Ali\AppData\Local\Programs\Eva\eva.exe"#)
    #expect(cmd == #""C:\Users\Ali\AppData\Local\Programs\Eva\eva.exe" gui --background"#)
}

// MARK: Instance

@Test func relaunchAsksTheRunningCopyToOpenExactlyOnce() throws {
    let dir = TempDir()
    let config = dir.file("eva-instance")
    let running = try #require(Instance.claim(config), "the first launch runs")
    #expect(!running.openRequested())

    #expect(Instance.claim(config) == nil)
    #expect(running.openRequested())
    #expect(!running.openRequested(), "one launch opens the window once")
}

@Test func otherProfilesAndUpdateRestartsAreNotBlocked() throws {
    let dir = TempDir()
    let config = dir.file("eva-restart")
    let running = try #require(Instance.claim(config))
    var other: Instance? = try #require(Instance.claim(dir.file("eva-restart.other")), "separate profiles are independent")
    #expect(!running.openRequested())
    other?.release()
    other = nil

    // An update starts the new copy while the old process is still exiting.
    running.release()
    #expect(!running.openRequested())
    #expect(Instance.claim(config) != nil)
}

// MARK: Connect

@Test func upsertsEvaMcpPreservingExistingServersAndStrippingUtf8Bom() throws {
    let dir = TempDir("eva-connect")
    let cfg = McpClient.cursor.configPath(in: dir.url)
    try FileManager.default.createDirectory(at: cfg.deletingLastPathComponent(), withIntermediateDirectories: true)
    // Seed with UTF-8 BOM and an existing MCP server
    try Data("\u{feff}{\"theme\":\"dark\",\"mcpServers\":{\"other\":{\"command\":\"node\"}}}".utf8).write(to: cfg)

    let exe = #"C:\Program Files\Eva\eva.exe"#
    // Dry-run leaves disk untouched
    let dry = try upsertMcpConfig(cfg, exePath: exe, dryRun: true)
    #expect(dry.contains("\"eva\""))
    #expect(!(try String(contentsOf: cfg, encoding: .utf8)).contains("\"eva\""))

    // Real write updates atomically and preserves `theme` and `other`
    try upsertMcpConfig(cfg, exePath: exe, dryRun: false)
    let written = try JSONValue(parsing: try String(contentsOf: cfg, encoding: .utf8))
    #expect(written["theme"] == "dark")
    #expect(written["mcpServers"]?["other"]?["command"] == "node")
    #expect(written["mcpServers"]?["eva"]?["args"] == ["mcp"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: cfg.deletingLastPathComponent().path) == ["mcp.json"])
}

@Test func connectLeavesBrokenFilesAloneAndKeepsPermissions() throws {
    let dir = TempDir()
    let cfg = McpClient.claude.configPath(in: dir.url)
    for bad in ["{not json", "[1]", "{\"mcpServers\":null}"] {
        try Data(bad.utf8).write(to: cfg)
        #expect(throws: (any Error).self) { try upsertMcpConfig(cfg, exePath: "/eva", dryRun: false) }
        #expect(try String(contentsOf: cfg, encoding: .utf8) == bad)
    }
    try Data("  \n".utf8).write(to: cfg)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cfg.path)
    try upsertMcpConfig(cfg, exePath: "/eva", dryRun: false)
    let mode = try FileManager.default.attributesOfItem(atPath: cfg.path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)
}

@Test func connectCoversEveryClientInTheGivenHome() throws {
    let dir = TempDir()
    var lines: [String] = []
    try runConnect("ALL", dryRun: false, home: dir.url, exe: "/Applications/Eva.app/Contents/MacOS/eva") { lines.append($0) }
    #expect(lines.count == 5)
    for client in McpClient.all {
        #expect(FileManager.default.fileExists(atPath: client.configPath(in: dir.url).path), "\(client.label)")
    }
    #expect(try McpClient.fromStrLoose(" AGY ") == [.antigravity])
    #expect(throws: (any Error).self) { try McpClient.fromStrLoose("vim") }
}

// MARK: Install

@Test func voiceIsInstalledOnlyWithBothPermissionsAndOnDeviceSpeech() {
    var status = VoiceSetupStatus(microphone: .granted, speech: .granted, onDevice: true)
    #expect(status.installed && status.problem == nil && !status.needsPrompt)
    status.speech = .notDetermined
    #expect(!status.installed && status.needsPrompt && status.problem != nil)
    status.speech = .denied
    #expect(!status.installed && !status.needsPrompt)
    #expect(status.problem?.contains("Speech Recognition") == true)
    status = VoiceSetupStatus(microphone: .restricted, speech: .granted, onDevice: true)
    #expect(status.problem?.contains("Microphone") == true)
    status = VoiceSetupStatus(microphone: .granted, speech: .granted, onDevice: false)
    #expect(!status.installed && status.problem?.contains("Dictation") == true)

    var config = VoiceConfig()
    config.enabled = false
    var expected = config
    expected.enabled = true
    VoiceSetup.configure(&config)
    #expect(config == expected)
}

// MARK: Art

@Test func welcomeArtworkRendersAtItsSourceSize() throws {
    let ribbon = try #require(EvaArtwork.ribbon)
    #expect(ribbon.width == 1400 && ribbon.height == 400)
    let letters = try #require(EvaArtwork.letters)
    #expect(letters.width == 960 && letters.height == 192)
}
