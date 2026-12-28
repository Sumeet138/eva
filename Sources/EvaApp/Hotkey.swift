// The global shortcut. Uses Carbon's hot keys, which need no permission.
import Carbon.HIToolbox
import EvaCore

struct Hotkey: Equatable, Sendable {
    var keyCode: UInt32
    /// Carbon's modifier flags.
    var modifiers: UInt32

    /// Reads a shortcut such as `Alt+Shift+Space`.
    static func parse(_ text: String) throws -> Hotkey {
        guard text.containsText("+") else { throw EvaError("Include Cmd, Ctrl, Option or Shift") }
        let help = EvaError("Use Cmd, Ctrl, Shift or Option with Space, a letter, number or function key")
        var modifiers: UInt32 = 0
        var key: UInt32?
        for part in text.split(separator: "+", omittingEmptySubsequences: false) {
            let name = String(part).trimmed().asciiLowercased()
            if let modifier = Self.modifiers[name] {
                guard modifiers & modifier == 0, key == nil else { throw help }
                modifiers |= modifier
            } else {
                guard key == nil, let code = keys[name] else { throw help }
                key = code
            }
        }
        guard let key, modifiers != 0 else { throw help }
        return Hotkey(keyCode: key, modifiers: modifiers)
    }

    private static let modifiers: [String: UInt32] = [
        "cmd": UInt32(cmdKey), "command": UInt32(cmdKey), "super": UInt32(cmdKey), "meta": UInt32(cmdKey),
        "ctrl": UInt32(controlKey), "control": UInt32(controlKey),
        "alt": UInt32(optionKey), "option": UInt32(optionKey), "shift": UInt32(shiftKey),
    ]

    private static let keys: [String: UInt32] = {
        let codes: [(String, Int)] = [
            ("space", kVK_Space),
            ("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D), ("e", kVK_ANSI_E),
            ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H), ("i", kVK_ANSI_I), ("j", kVK_ANSI_J),
            ("k", kVK_ANSI_K), ("l", kVK_ANSI_L), ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O),
            ("p", kVK_ANSI_P), ("q", kVK_ANSI_Q), ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T),
            ("u", kVK_ANSI_U), ("v", kVK_ANSI_V), ("w", kVK_ANSI_W), ("x", kVK_ANSI_X), ("y", kVK_ANSI_Y),
            ("z", kVK_ANSI_Z),
            ("0", kVK_ANSI_0), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2), ("3", kVK_ANSI_3), ("4", kVK_ANSI_4),
            ("5", kVK_ANSI_5), ("6", kVK_ANSI_6), ("7", kVK_ANSI_7), ("8", kVK_ANSI_8), ("9", kVK_ANSI_9),
            ("f1", kVK_F1), ("f2", kVK_F2), ("f3", kVK_F3), ("f4", kVK_F4), ("f5", kVK_F5), ("f6", kVK_F6),
            ("f7", kVK_F7), ("f8", kVK_F8), ("f9", kVK_F9), ("f10", kVK_F10), ("f11", kVK_F11), ("f12", kVK_F12),
            ("f13", kVK_F13), ("f14", kVK_F14), ("f15", kVK_F15), ("f16", kVK_F16), ("f17", kVK_F17),
            ("f18", kVK_F18), ("f19", kVK_F19), ("f20", kVK_F20),
        ]
        return Dictionary(uniqueKeysWithValues: codes.map { ($0.0, UInt32($0.1)) })
    }()
}

/// Works in every app until it is released. Needs the app's event loop.
@MainActor final class GlobalHotkey {
    fileprivate let action: () -> Void
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?

    init(_ hotkey: Hotkey, action: @escaping () -> Void) throws {
        self.action = action
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated {
                    Unmanaged<GlobalHotkey>.fromOpaque(context).takeUnretainedValue().action()
                }
                return noErr
            }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        let id = EventHotKeyID(signature: 0x4556_4531, id: 1) // "EVA1"
        guard installed == noErr, RegisterEventHotKey(
            hotkey.keyCode, hotkey.modifiers, id, GetApplicationEventTarget(), 0, &key) == noErr
        else {
            release()
            throw EvaError("Another app uses this shortcut")
        }
    }

    func release() {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
        key = nil
        handler = nil
    }
}
