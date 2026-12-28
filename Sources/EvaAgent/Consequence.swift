// Decides whether a step sends, publishes, buys or deletes by looking at the control it will really touch. The words
// and rules are those of `isConsequentialStep`, which sees only what the model wrote.

import EvaAccessibility
import EvaCore
import EvaProviders

struct StepTarget {
    /// The control the step acts on. `nil` when the snapshot does not show one there.
    var node: UiNode?
    /// The name that needs the user's approval. `nil` when the step is harmless.
    var consequence: String?

    var isConsequential: Bool { consequence != nil }
}

/// The text without line breaks, and without the "…" or arrows around the words of a label such as "Delete…".
private func label(_ text: String) -> String {
    String(text.splitWhitespace().joined(separator: " ").trimmingScalars { !$0.isAlphanumeric })
}

/// The word that makes pressing `node` consequential. A press in a text field only puts the cursor there.
private func pressConsequence(_ node: UiNode) -> String? {
    if node.role == "edit" { return nil }
    return [node.name, node.value, node.help, node.automationId].lazy.compactMap { $0 }.first {
        isConsequentialStep("click", ["name": .string(label($0))])
    }
}

/// The name of `field` when Return in it sends what was typed.
private func submitConsequence(_ field: UiNode) -> String? {
    [field.name, field.help ?? ""].first {
        isConsequentialStep("type_text", ["name": .string($0), "press_enter": true])
    }
}

/// Modifiers in one order and spelling, so that "Return+Command" is found in the list of `isConsequentialStep`.
private func isSubmitShortcut(_ keys: [String]) -> Bool {
    let modifiers = ["ctrl", "cmd", "option", "alt", "shift"].filter(keys.contains)
    let mains = keys.filter { !modifiers.contains($0) }
    guard mains.count == 1, let main = mains.first else { return false }
    return (main == "enter" ? ["enter", "return"] : [main]).contains {
        isConsequentialStep("hotkey", ["keys": .string((modifiers + [$0]).joined(separator: "+"))])
    }
}

func keyNames(_ combo: String) -> [String] {
    combo.asciiLowercased().unicodeScalars.split { $0 == "+" || $0.properties.isWhitespace }.map { part in
        switch String(part) {
        case "control": return "ctrl"
        case "command", "win", "super", "meta", "lwin": return "cmd"
        case "opt": return "option"
        case "return": return "enter"
        case let key: return key
        }
    }
}

/// The control under a point: the smallest one that can be pressed and the smallest of any kind, such as the text
/// inside an unnamed button.
func controls(at x: Int, _ y: Int, _ snap: UiSnapshot) -> [UiNode] {
    let hit = snap.nodes.filter { $0.rect.containsPoint(x, y) }.sorted { $0.rect.area < $1.rect.area }
    let control = hit.first(where: \.isInteractive)
    // Text inside a field is what was typed or a placeholder.
    return (control?.role == "edit" ? [control] : [control, hit.first]).compactMap { $0 }
}

/// Resolves the target of a step in the same order as `ToolExecutor`. `typedInto` is the field that the steps before
/// this one put the cursor in, which `snap` may not show yet.
func stepTarget(
    _ tool: String, _ args: JSONValue, on snap: UiSnapshot?, numbers: NumberOverlayStore, typedInto: UiNode? = nil
) -> StepTarget {
    func text(_ key: String) -> String? { args[key]?.stringValue }
    let named = snap?.findNode(id: text("id"), name: text("name"))
    /// What the model wrote counts as well.
    let written: String? = isConsequentialStep(tool, args) ? label(text("name") ?? "") : nil
    func press(_ nodes: [UiNode]) -> StepTarget {
        StepTarget(node: nodes.first, consequence: written ?? nodes.lazy.compactMap(pressConsequence).first)
    }

    switch tool {
    case "click", "click_number":
        if tool == "click", let named { return press([named]) }
        if let n = args["number"]?.uintValue, let (_, badge) = numbers.resolve(Int(clamping: n)) {
            // The badge is what the user saw, the snapshot may be newer.
            let shown = UiNode(id: badge.elementId, role: badge.role, name: badge.name, rect: badge.rect, isEnabled: true)
            return press([shown] + (snap?.findNode(id: badge.elementId, name: nil).map { [$0] } ?? []))
        }
        if tool == "click", let snap, let x = args["x"]?.intValue, let y = args["y"]?.intValue {
            return press(controls(at: x, y, snap))
        }
        return press([])
    case "toggle", "select", "expand":
        return press(named.map { [$0] } ?? [])
    case "type_text":
        let fields = named.map { [$0] } ?? focused(snap, typedInto)
        // A line break at the end presses Return too.
        let submits = args["press_enter"]?.boolValue == true || (text("text") ?? "").endsWith("\n")
        return StepTarget(
            node: fields.first,
            consequence: written ?? (submits ? fields.lazy.compactMap(submitConsequence).first : nil))
    case "hotkey", "press", "press_key", "keypress", "key", "hold_key":
        let keys = keyNames(extractHotkeyString(args)), fields = focused(snap, typedInto)
        if written != nil || isSubmitShortcut(keys) {
            return StepTarget(node: fields.first, consequence: fields.first?.name ?? "")
        }
        guard keys == ["enter"] || keys == ["space"] else { return StepTarget() }
        // Return sends from a message field, and both keys press the button that has the focus.
        let sends = keys == ["enter"] ? fields.lazy.compactMap(submitConsequence).first : nil
        return StepTarget(node: fields.first, consequence: sends ?? fields.lazy.compactMap(pressConsequence).first)
    default:
        return StepTarget(consequence: written)
    }
}

private func focused(_ snap: UiSnapshot?, _ typedInto: UiNode?) -> [UiNode] {
    [typedInto, snap?.nodes.first(where: \.hasFocus)].compactMap { $0 }
}

/// What the confirmation popup says. Names the real control when the step does not.
func confirmationCaption(_ tool: String, _ args: JSONValue, _ target: StepTarget) -> String {
    let name = target.consequence.flatMap { $0.isEmpty ? nil : $0 } ?? target.node?.name ?? ""
    switch tool {
    case "click", "select", "toggle":
        return actionCaption(tool, ["name": .string(name)])
    case "click_number": return actionCaption("click", ["name": .string(name)])
    case "type_text": return "Typing and pressing Enter" + (name.isEmpty ? "" : " in \(truncateStr(name, 30))")
    default:
        let caption = actionCaption(tool, args)
        return name.isEmpty ? caption : "\(caption) in \(truncateStr(name, 30))"
    }
}
