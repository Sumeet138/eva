import AppKit

/// What the menu shows besides its commands.
struct MenuState: Equatable {
    /// Provider and model.
    var provider: String
    /// The agent's latest status or a problem, one line each.
    var notes: [String] = []
    var shortcut: String?
    var listening = false
    var canStop = false
    var permissionsMissing = false
    /// Eva draws its own pointer where it is about to act.
    var showsPointer = true

    static func shortened(_ text: String) -> String {
        let line = NotchText.flat(text)
        return line.count > 70 ? line.prefix(69) + "…" : line
    }
}

@MainActor final class MenuBarItem: NSObject, NSMenuDelegate {
    var state: () -> MenuState = { MenuState(provider: "") }
    var onType: () -> Void = {}
    var onToggleMicrophone: () -> Void = {}
    var onStop: () -> Void = {}
    var onPermissions: () -> Void = {}
    var onTogglePointer: () -> Void = {}
    var onOpenLog: () -> Void = {}

    private var item: NSStatusItem?

    func show() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let mark = menuBarMark() {
            item.button?.image = NSImage(cgImage: mark, size: NSSize(width: 18, height: 18))
        } else {
            item.button?.image = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: nil)
        }
        item.button?.setAccessibilityLabel("Eva")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        self.item = item
    }

    func close() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let state = state()
        menu.removeAllItems()
        func note(_ text: String) { menu.addItem(withTitle: text, action: nil, keyEquivalent: "").isEnabled = false }
        func command(_ title: String, _ action: Selector, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
        }
        note(state.provider)
        state.notes.filter { !$0.isEmpty }.forEach { note(MenuState.shortened($0)) }
        menu.addItem(.separator())
        command("Type a command…", #selector(type))
        command("Toggle microphone" + (state.shortcut.map { " (\($0))" } ?? ""), #selector(toggleMicrophone))
        menu.items.last?.state = state.listening ? .on : .off
        command("Stop", #selector(stop), enabled: state.canStop)
        command("Show Eva's pointer", #selector(togglePointer))
        menu.items.last?.state = state.showsPointer ? .on : .off
        if state.permissionsMissing { command("Permissions…", #selector(permissions)) }
        command("Open developer log", #selector(openLog))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Eva", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func type() { onType() }
    @objc private func toggleMicrophone() { onToggleMicrophone() }
    @objc private func stop() { onStop() }
    @objc private func permissions() { onPermissions() }
    @objc private func togglePointer() { onTogglePointer() }
    @objc private func openLog() { onOpenLog() }
}
