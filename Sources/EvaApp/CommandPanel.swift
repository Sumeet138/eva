// "Type a command…": one text field over the app the user is in.
import AppKit

private final class KeyPanel: NSPanel {
    // Without this a borderless or non-activating panel gets no typing.
    override var canBecomeKey: Bool { true }
}

@MainActor final class CommandPanel: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    /// Return was pressed. The panel is closed by then, so the user's app is in front again.
    var onSubmit: (String) -> Void = { _ in }

    private var panel: NSPanel?
    private let field = NSTextField()

    func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            panel.setFrameOrigin(CGPoint(x: area.midX - panel.frame.width / 2, y: area.maxY - area.height * 0.3))
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    func close() { panel?.orderOut(nil) }

    private func makePanel() -> NSPanel {
        // Non-activating: the user's app stays the active one, so the task starts there.
        let panel = KeyPanel(
            contentRect: CGRect(x: 0, y: 0, width: 520, height: 56),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        // The title is how the agent recognises its own windows.
        panel.title = "Eva"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        field.placeholderString = "What should Eva do?"
        field.setAccessibilityLabel("Command for Eva")
        field.font = .systemFont(ofSize: 20)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false

        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.addSubview(field)
        panel.contentView = background
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 18),
            field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -18),
            field.centerYAnchor.constraint(equalTo: background.centerYAnchor),
        ])
        return panel
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let text = field.stringValue
            field.stringValue = ""
            close()
            onSubmit(text)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            close()
            return true
        default: return false
        }
    }
}

/// Menu bar apps have no Edit menu on screen, but without one Cmd+V and the like do nothing.
@MainActor func editingMenu() -> NSMenu {
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let main = NSMenu()
    // The first menu is the app's own.
    main.addItem(NSMenuItem())
    let item = NSMenuItem()
    item.submenu = edit
    main.addItem(item)
    return main
}
