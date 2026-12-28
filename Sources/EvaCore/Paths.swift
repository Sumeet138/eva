import Foundation

public typealias Uuid = UUID

extension UUID {
    /// The lowercase form. Use it for ids in files and folder names; `uuidString` is uppercase.
    public var hyphenated: String { uuidString.lowercased() }
}

/// Per-user folders.
public enum Paths {
    /// Named in the instructions sent to models.
    public static let os = "macOS"
    public static let transcribeLib = "libtranscribe.dylib"
    public static let onnxLib = "libonnxruntime.dylib"

    public static func homeDir() -> URL? {
        guard let raw = getenv("HOME") else { return nil }
        let home = String(cString: raw)
        return home.isEmpty ? nil : URL(filePath: home, directoryHint: .isDirectory)
    }

    private static func appSupport() -> URL? {
        homeDir()?.appending(path: "Library/Application Support", directoryHint: .isDirectory)
    }

    /// Parent of the settings folder. Settings can hold API keys, so temp is only a last resort.
    public static func configRoot() -> URL {
        appSupport() ?? FileManager.default.temporaryDirectory
    }

    /// Parent of large local files such as speech models.
    public static func localDataRoot() -> URL? { appSupport() }
}

extension URL {
    func file(_ relative: String) -> URL { appending(path: relative, directoryHint: .notDirectory) }

    var isFile: Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
    }

    /// `fs::read_to_string`
    func readText() throws -> String {
        guard let text = String(data: try Data(contentsOf: self), encoding: .utf8) else {
            throw EvaError("stream did not contain valid UTF-8")
        }
        return text
    }

    /// `fs::write`
    func writeText(_ text: String) throws { try Data(text.utf8).write(to: self) }

    /// `fs::read_dir`, in name order. `nil` when the folder cannot be read.
    func entries() -> [URL]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return nil }
        return names.sorted().map(file)
    }

    func createDirectories() throws {
        try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
    }
}
