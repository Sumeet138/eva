// Application folders and the `open` command.
import EvaCore
import Foundation

/// Finder lives outside the application folders.
let builtins: [(String, String)] = [("Finder", "/System/Library/CoreServices/Finder.app")]

private func appFolders() -> [String] {
    ["/Applications", "/System/Applications", homePath() + "/Applications"]
}

private func isDirectory(_ path: String) -> Bool {
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
}

func scanInstalled(_ map: inout [String: InstalledApp]) {
    func scan(_ dir: String, _ depth: Int) {
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
            let path = dir + "/" + entry
            let file = entry as NSString
            if file.pathExtension.equalsIgnoringASCIICase("app") {
                let name = file.deletingPathExtension
                if isSelfAppName(name) || name.asciiLowercased().containsText("uninstall") { continue }
                let key = name.asciiLowercased()
                if map[key] == nil {
                    map[key] = InstalledApp(name: name, launchTarget: path, source: "applications")
                }
            } else if depth < 2 && isDirectory(path) {
                scan(path, depth + 1)
            }
        }
    }
    for folder in appFolders() { scan(folder, 0) }
}

/// Includes the Windows names people may still use.
func appAlias(_ query: String) -> String? {
    switch query {
    case "calc": return "Calculator"
    case "explorer", "file explorer", "files": return "Finder"
    case "notepad": return "TextEdit"
    case "chrome": return "Google Chrome"
    case "edge": return "Microsoft Edge"
    case "settings", "windows settings", "system preferences", "control panel": return "System Settings"
    case "cmd", "command prompt", "powershell": return "Terminal"
    case "task manager": return "Activity Monitor"
    case "vscode", "vs code": return "Visual Studio Code"
    default: return nil
    }
}

private let privateBrowsers: [(app: String, flags: [String], label: String)] = [
    ("Google Chrome", ["--incognito", "--new-window"], "Chrome Incognito"),
    ("Microsoft Edge", ["--inprivate", "--new-window"], "Edge InPrivate"),
    ("Brave Browser", ["--incognito", "--new-window"], "Brave Private"),
    ("Firefox", ["-private-window"], "Firefox Private"),
]

func openPrivate(_ url: String) throws -> String? {
    for browser in privateBrowsers {
        if let path = appFolders().map({ "\($0)/\(browser.app).app" }).first(where: FileManager.default.fileExists(atPath:)) {
            // A new instance hands the flags to the browser that is already running.
            try runOpen(["-na", path, "--args"] + browser.flags + [url])
            return browser.label
        }
    }
    return nil
}

/// The arguments `open` gets for a target and optional app arguments.
func openArguments(_ target: String, _ args: String?) -> [String] {
    let isUrl = target.containsText("://") || ["mailto:", "x-apple."].contains { target.startsWith($0) }
    let isApp = target.endsWith(".app") || !(isUrl || FileManager.default.fileExists(atPath: target))
    if !isApp { return [target] }
    var out = ["-a", target]
    if let args = args?.trimmed(), !args.isEmpty {
        let path = AppCatalog.resolveKnownPath(args)
        if FileManager.default.fileExists(atPath: path) {
            out.append(path)
        } else if args.containsText("://") && !args.containsText(" ") {
            out.append(args)
        } else {
            out.append("--args")
            out += args.splitWhitespace()
        }
    }
    return out
}

func shellExecute(_ target: String, _ args: String?) throws {
    try runOpen(openArguments(target, args))
}

private func runOpen(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = arguments
    let errors = Pipe()
    process.standardOutput = FileHandle.nullDevice
    process.standardError = errors
    do {
        try process.run()
    } catch {
        throw EvaError("failed to run the macOS open command: \(error.localizedDescription)")
    }
    let output = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        throw EvaError(String(decoding: output, as: UTF8.self).trimmed())
    }
}
