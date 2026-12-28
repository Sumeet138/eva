// Starts the watch on the user's keyboard and mouse, and tells it which shortcuts are Eva's own.
import Carbon.HIToolbox
import CoreGraphics
import EvaCore
import EvaDesktop

/// True when the key event is `hotkey`. Only the four modifier keys of a shortcut are compared.
func matches(_ hotkey: Hotkey, keyCode: Int64, flags: CGEventFlags) -> Bool {
    var wanted: CGEventFlags = []
    if hotkey.modifiers & UInt32(cmdKey) != 0 { wanted.insert(.maskCommand) }
    if hotkey.modifiers & UInt32(optionKey) != 0 { wanted.insert(.maskAlternate) }
    if hotkey.modifiers & UInt32(shiftKey) != 0 { wanted.insert(.maskShift) }
    if hotkey.modifiers & UInt32(controlKey) != 0 { wanted.insert(.maskControl) }
    let held = flags.intersection([.maskCommand, .maskAlternate, .maskShift, .maskControl])
    return keyCode == Int64(hotkey.keyCode) && held == wanted
}

/// The shortcut that opens Eva hands control back. The Lens shortcut is Eva's too, but its selection
/// is made with the mouse, which still counts as the user's.
func startInputTap(_ hotkeys: HotkeyConfig, onStop: @escaping @Sendable () -> Void) -> InputTap {
    let open = try? Hotkey.parse(hotkeys.toggleNotch)
    let lens = try? Hotkey.parse(hotkeys.evaLens)
    return InputTap.start(InputTap.Hooks(
        isHandBack: { code, flags in open.map { matches($0, keyCode: code, flags: flags) } ?? false },
        isOwnShortcut: { code, flags in lens.map { matches($0, keyCode: code, flags: flags) } ?? false },
        onStop: onStop))
}
