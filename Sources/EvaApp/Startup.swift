// Login startup registration. The setting is accepted but does nothing on macOS yet.
import Foundation

/// The quoted command line that launches Eva in the background.
public func startupCommand(_ exe: String) -> String {
    "\"\(exe)\" gui --background"
}

/// Enables or disables starting Eva automatically when the current user signs in.
public func setLaunchAtStartup(_ enabled: Bool) throws {}

public func isLaunchAtStartupEnabled() -> Bool { false }
