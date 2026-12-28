import Foundation
import Testing
@testable import EvaCore

@Test func settingsLiveInApplicationSupportNotTemp() throws {
    let home = try #require(Paths.homeDir()).path
    let path = AppConfig.configPath().path
    #expect(path.hasPrefix(home + "/Library/Application Support/Eva-Computer/"))
    #expect(!path.hasPrefix(FileManager.default.temporaryDirectory.path))
    #expect(Paths.localDataRoot()?.path == home + "/Library/Application Support")
}
