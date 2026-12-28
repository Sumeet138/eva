import EvaCore
import EvaProviders
import Foundation
import Testing
@testable import EvaApp

/// Keeps everything in memory. Nothing is saved.
private final class Host: AccountHost {
    var cfgSnapshot = AppConfig()
    var providers: [ProviderStatus] = []
    var addingAccount: ProviderKind?
    var accountName = ""
    var removeConfirm = false
    var signoutConfirm: ProviderKind?
    var connectionNote: String?
    var byokTestStatus: String?
    var toast: String?
    var settingsPage = 2
    var connecting: ProviderKind?
    var liveRunning = false
    var testRunning = false
    var discoveringProviders = false
    var calls: [String] = []

    func reloadTextFields() { calls.append("fields") }
    func commitConfig(saveToDisk: Bool) {
        cfgSnapshot.saveModel()
        calls.append("commit")
    }
    func resetSession() { calls.append("reset") }
    func triggerProviderDiscovery(live: Bool) { calls.append("discover \(live)") }
    func prewarmSelectedProvider() { calls.append("prewarm") }
    func disconnectAccount(_ kind: ProviderKind, id: UUID) { calls.append("disconnect \(kind.id)") }
}

@Test func addingSwitchingAndRemovingAnAccount() throws {
    let host = Host()
    let original = (host.cfgSnapshot.provider, host.cfgSnapshot.model)
    host.beginAddingAccount()
    #expect(host.addingAccount == original.0)
    host.addingAccount = .codex
    host.accountName = "Work"
    host.createAccount()
    let id = try #require(host.cfgSnapshot.accountId(.codex))
    #expect(host.cfgSnapshot.provider == .codex)
    #expect(host.accountName == "" && host.addingAccount == nil)
    #expect(host.connectionNote == "Account added. Select Sign in to connect it in the provider window.")
    #expect(host.calls == ["fields", "commit", "reset", "discover false"])
    #expect(host.accountChoices(.codex).map(\.name) == ["Default", "Work"])
    #expect(host.accountChoices(.codex).map(\.selected) == [false, true])

    host.calls = []
    host.chooseAccount(.codex, id: nil)
    #expect(host.cfgSnapshot.accountId(.codex) == nil)
    #expect(host.calls == ["fields", "commit", "reset", "discover false"])

    host.chooseAccount(.codex, id: id)
    host.calls = []
    host.removeAccount()
    #expect(host.removeConfirm && host.calls.isEmpty)
    host.removeAccount()
    #expect(host.cfgSnapshot.accounts.isEmpty && !host.removeConfirm)
    #expect(host.calls == ["disconnect codex", "fields", "commit", "reset", "discover false"])
    #expect(host.cfgSnapshot.defaultModels[.codex]?.model == host.cfgSnapshot.model)
    #expect(host.accountChoices(.codex).isEmpty)
}

@Test func byokAccountsOpenTheModelSettingsAndBadNamesAreExplained() {
    let host = Host()
    host.addingAccount = .openAiByok
    host.accountName = "Default"
    host.createAccount()
    #expect(host.connectionNote == "Choose another account name." && host.calls.isEmpty)
    host.accountName = "Local"
    host.createAccount()
    #expect(host.settingsPage == 0)
    #expect(host.toast == "Set the endpoint, API key and model, then test the connection.")
}

@Test func nothingChangesWhileConnecting() {
    let host = Host()
    host.connecting = .codex
    host.addingAccount = .codex
    host.accountName = "Work"
    host.createAccount()
    host.chooseAccount(.claude, id: nil)
    #expect(host.cfgSnapshot.accounts.isEmpty && host.calls.isEmpty)
    #expect(host.accountsBusy && host.accountPickerDisabled)
}

@Test func onlySomeProvidersHaveSeparateAccounts() {
    #expect(ProviderKind.all.filter(supportsAccounts) .allSatisfy {
        $0.isByok || [.antigravity, .codex, .claude].contains($0)
    })
    #expect(!supportsAccounts(.cursor))
    #expect(accountDriverName(.openAiByok) == "OpenAI compatible")
    let host = Host()
    host.cfgSnapshot.provider = .cursor
    host.beginAddingAccount()
    #expect(host.addingAccount == .codex)
}
