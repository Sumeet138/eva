// Provider account management. The window's state conforms to `AccountHost` and gets the same operations.
import EvaCore
import EvaProviders
import Foundation

public func supportsAccounts(_ kind: ProviderKind) -> Bool {
    kind.isByok || kind == .antigravity || kind == .codex || kind == .claude
}

/// Name shown on an "add account" driver button.
public func accountDriverName(_ kind: ProviderKind) -> String {
    kind == .openAiByok ? "OpenAI compatible" : kind.displayName
}

public struct AccountChoice: Equatable, Sendable {
    /// `nil` is the provider's default account.
    public var id: UUID?
    public var name: String
    public var selected: Bool
}

public struct AccountControlState: Equatable, Sendable {
    /// Show the sign in / install button.
    public var showProviderButton: Bool
    /// Show "Sign out", preceded by "Cancel" while confirming.
    public var showSignOut: Bool
    public var confirmingSignOut: Bool
    public var signOutDisabled: Bool
    public var signOutLabel: String { confirmingSignOut ? "Confirm sign out" : "Sign out" }
}

public protocol AccountHost: AnyObject {
    var cfgSnapshot: AppConfig { get set }
    var providers: [ProviderStatus] { get set }
    var addingAccount: ProviderKind? { get set }
    var accountName: String { get set }
    var removeConfirm: Bool { get set }
    var signoutConfirm: ProviderKind? { get set }
    var connectionNote: String? { get set }
    var byokTestStatus: String? { get set }
    var toast: String? { get set }
    var settingsPage: Int { get set }
    var connecting: ProviderKind? { get }
    var liveRunning: Bool { get }
    var testRunning: Bool { get }
    var discoveringProviders: Bool { get }

    /// Reset the model, API key and endpoint fields from `cfgSnapshot`.
    func reloadTextFields()
    func commitConfig(saveToDisk: Bool)
    /// Set the agent's new-session signal.
    func resetSession()
    func triggerProviderDiscovery(live: Bool)
    func prewarmSelectedProvider()
    /// `providers.forAccount(id).disconnect(kind)`, without waiting.
    func disconnectAccount(_ kind: ProviderKind, id: UUID)
}

extension AccountHost {
    public var accountsBusy: Bool { connecting != nil || liveRunning || testRunning }

    func reloadAccount() {
        reloadTextFields()
        removeConfirm = false
        signoutConfirm = nil
        connectionNote = nil
        byokTestStatus = nil
        addingAccount = nil
        commitConfig(saveToDisk: true)
    }

    public func chooseAccount(_ kind: ProviderKind, id: UUID?) {
        if connecting != nil { return }
        let changed = cfgSnapshot.accountId(kind) != id
        cfgSnapshot.selectAccount(kind, id: id, fallback: fallbackModels(kind).first?.id ?? "")
        reloadAccount()
        if changed {
            resetSession()
            refreshAccount(kind)
        } else if providers.contains(where: { $0.kind == kind && $0.signedIn != false }) {
            prewarmSelectedProvider()
        }
    }

    func refreshAccount(_ kind: ProviderKind) {
        if let index = providers.firstIndex(where: { $0.kind == kind }) {
            providers[index].signedIn = nil
            providers[index].models = fallbackModels(kind)
        }
        // A new account must be able to sign in without waiting for every
        // provider's model catalog to connect.
        triggerProviderDiscovery(live: false)
    }

    public func createAccount() {
        guard let kind = addingAccount else { return }
        if !supportsAccounts(kind) || connecting != nil { return }
        let model = kind == cfgSnapshot.provider ? cfgSnapshot.model : fallbackModels(kind).first?.id ?? ""
        do {
            try cfgSnapshot.addAccount(kind, name: accountName, model: model)
        } catch {
            connectionNote = error.localizedDescription
            return
        }
        accountName = ""
        reloadAccount()
        resetSession()
        refreshAccount(kind)
        if kind.isByok {
            settingsPage = 0
            toast = "Set the endpoint, API key and model, then test the connection."
        } else {
            connectionNote = "Account added. Select Sign in to connect it in the provider window."
        }
    }

    /// The first call asks for confirmation, the second removes the selected named account.
    public func removeAccount() {
        let kind = cfgSnapshot.provider
        guard let id = cfgSnapshot.accountId(kind) else { return }
        if !removeConfirm {
            removeConfirm = true
            connectionNote = "Remove this entry? Sign out first to revoke CLI access. Local CLI files will remain."
            return
        }
        disconnectAccount(kind, id: id)
        cfgSnapshot.accounts.removeAll { $0.id == id }
        // Select the default before persisting, without saving the removed model as the default.
        if let choice = cfgSnapshot.defaultModels[kind] {
            cfgSnapshot.model = choice.model
            cfgSnapshot.reasoningEffort = choice.effort
        } else {
            cfgSnapshot.model = fallbackModels(kind).first?.id ?? ""
        }
        reloadAccount()
        resetSession()
        refreshAccount(kind)
    }

    /// "+ Add provider".
    public func beginAddingAccount() {
        let kind = cfgSnapshot.provider
        addingAccount = supportsAccounts(kind) ? kind : .codex
        signoutConfirm = nil
        removeConfirm = false
        connectionNote = nil
    }

    public func cancelAddingAccount() {
        addingAccount = nil
        accountName = ""
    }

    public func cancelSignOut() {
        signoutConfirm = nil
        connectionNote = nil
    }

    public func cancelRemoveAccount() {
        removeConfirm = false
        connectionNote = nil
    }

    /// The buttons beside one provider.
    public func accountControls(_ provider: ProviderStatus) -> AccountControlState {
        let kind = provider.kind
        return AccountControlState(
            showProviderButton: kind.isByok || provider.signedIn != true || connecting == kind,
            showSignOut: provider.installed && !kind.isByok && provider.signedIn != false && connecting == nil,
            confirmingSignOut: signoutConfirm == kind,
            signOutDisabled: accountsBusy || discoveringProviders)
    }

    /// The account switcher for a provider. Empty when it has no named accounts.
    public func accountChoices(_ kind: ProviderKind) -> [AccountChoice] {
        let named = cfgSnapshot.accounts.filter { $0.kind == kind }
        if named.isEmpty { return [] }
        let current = cfgSnapshot.accountId(kind)
        return ([(nil, "Default")] + named.map { (Optional($0.id), $0.name) }).map {
            AccountChoice(id: $0.0, name: $0.1, selected: $0.0 == current)
        }
    }

    public var accountPickerDisabled: Bool { connecting != nil || liveRunning }
}
