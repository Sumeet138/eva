// One running app per profile. A locked file next to the
// settings marks the running copy. Finder and the Dock already reopen a running app, so this covers
// a second copy of the app and launches from Terminal.
import Darwin
import Foundation

/// Held by the running copy. The system drops the lock with the process, so a crash never blocks
/// the next launch.
public final class Instance: @unchecked Sendable {
    private let mutex = NSLock()
    private var descriptor: Int32?
    private let request: String

    private init(descriptor: Int32?, request: String) {
        self.descriptor = descriptor
        self.request = request
    }

    deinit { release() }

    /// Returns `nil` after asking the copy that already runs to show its window.
    public static func claim(_ config: URL) -> Instance? {
        let request = config.path + ".open"
        var failure: String?
        do {
            try FileManager.default.createDirectory(
                at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            failure = error.localizedDescription
        }
        if failure == nil {
            let file = open(config.path + ".lock", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o666)
            if file < 0 {
                failure = String(cString: strerror(errno))
            } else if flock(file, LOCK_EX | LOCK_NB) == 0 {
                unlink(request)
                return Instance(descriptor: file, request: request)
            } else {
                let code = errno
                close(file)
                if code == EWOULDBLOCK {
                    let asked = open(request, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o666)
                    if asked < 0 {
                        appLog.warning("Could not reach the running copy: \(String(cString: strerror(errno)), privacy: .public)")
                    } else {
                        close(asked)
                    }
                    return nil
                }
                failure = String(cString: strerror(code))
            }
        }
        // Starting twice is better than not starting.
        appLog.warning("Could not check for a running copy: \(failure ?? "", privacy: .public)")
        return Instance(descriptor: nil, request: request)
    }

    /// Whether another launch asked for the window since the last call.
    public func openRequested() -> Bool {
        mutex.withLock { descriptor != nil } && unlink(request) == 0
    }

    /// Lets the next launch start normally. Call before restarting for an update.
    public func release() {
        mutex.withLock {
            if let descriptor { close(descriptor) }
            descriptor = nil
        }
    }
}
