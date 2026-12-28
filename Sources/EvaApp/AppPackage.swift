// `Eva.app`. The release asset is a zip of the bundle.
import Darwin
import EvaCore
import Foundation
import os

let appLog = Logger(subsystem: "Eva-Computer", category: "app")

/// Where the app is installed and how a downloaded update replaces it.
public enum AppPackage {
    public static let asset = "Eva-macOS-arm64.zip"
    static let bundle = "Eva.app"

    /// The running bundle, or an error for a bare `eva` binary.
    public static func installedPath() throws -> URL {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { throw EvaError("Could not locate the running program") }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return try installedPath(executable: URL(filePath: path, directoryHint: .notDirectory))
    }

    static func installedPath(executable: URL) throws -> URL {
        var current = executable.path
        while current != "/" && !current.isEmpty {
            if (current as NSString).pathExtension == "app" {
                return URL(filePath: current, directoryHint: .isDirectory)
            }
            current = (current as NSString).deletingLastPathComponent
        }
        throw EvaError("Move Eva to Applications to install updates")
    }

    public static func updatesDir() throws -> URL {
        guard let root = Paths.localDataRoot() else { throw EvaError("Missing home folder") }
        return root.appending(path: "Eva-Computer/Updates", directoryHint: .isDirectory)
    }

    /// Unpacks next to `target`, so the swap is two renames on one volume.
    public static func replaceBundle(_ target: URL, archive: URL) throws {
        let folder = target.deletingLastPathComponent()
        let stage = folder.appending(path: ".eva-update-\(getpid())", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        } catch {
            throw EvaError("Eva cannot write to its folder. Move it to Applications.")
        }
        defer { try? FileManager.default.removeItem(at: stage) }
        try swap(target, archive, stage)
    }

    private static func swap(_ target: URL, _ archive: URL, _ stage: URL) throws {
        let ok = try run("/usr/bin/ditto", ["-x", "-k", archive.path, stage.path])
        let next = stage.appending(path: bundle, directoryHint: .isDirectory)
        var directory: ObjCBool = false
        guard ok, FileManager.default.fileExists(atPath: next.path, isDirectory: &directory), directory.boolValue else {
            throw EvaError("The update could not be unpacked")
        }
        let previous = stage.appending(path: "previous.app", directoryHint: .isDirectory)
        try rename(target, to: previous)
        do {
            try rename(next, to: target)
        } catch {
            try rename(previous, to: target)
            throw error
        }
    }

    private static func rename(_ from: URL, to: URL) throws {
        try FileManager.default.moveItem(atPath: from.path, toPath: to.path)
    }

    @discardableResult
    static func run(_ program: String, _ arguments: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    public static func launch(_ bundle: URL) throws {
        guard try run("/usr/bin/open", ["-n", bundle.path]) else { throw EvaError("Eva was updated. Open it again.") }
    }

    public static func reportError(_ error: any Error) {
        let message = error.localizedDescription
        appLog.error("\(message, privacy: .public)")
        _ = try? run("/usr/bin/osascript", [
            "-e", "on run argv", "-e", "display alert \"Eva\" message (item 1 of argv)", "-e", "end run", message,
        ])
    }
}
