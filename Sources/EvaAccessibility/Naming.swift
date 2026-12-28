// How a control gets its name. Snapshots and the check right before a click must agree on it, or every control
// that is named by its children looks as if it had changed.

import ApplicationServices
import EvaCore

/// The part of an accessibility tree that naming reads. Tests use a tree in memory.
protocol NamedElement {
    func text(_ attribute: String) -> String?
    func element(_ attribute: String) -> Self?
    func children(max: Int) -> [Self]
}

struct LiveElement: NamedElement {
    var el: AXUIElement

    func text(_ attribute: String) -> String? { AX.text(el, attribute) }
    func element(_ attribute: String) -> LiveElement? { AX.element(el, attribute).map(LiveElement.init) }
    func children(max: Int) -> [LiveElement] { AX.elementsCapped(el, "AXChildren", max: max).map(LiveElement.init) }
}

/// Label of a row, link or button that only its text children carry.
private func firstText(_ el: some NamedElement, depth: Int) -> String? {
    for child in el.children(max: 8) {
        var found: String?
        switch child.text("AXRole") {
        case "AXStaticText", "AXTextField": found = child.text("AXValue")
        case "AXImage", "AXHeading": found = child.text("AXTitle") ?? child.text("AXDescription")
        default: break
        }
        if found == nil && depth > 0 { found = firstText(child, depth: depth - 1) }
        if let found { return found }
    }
    return nil
}

/// `role` is the short role. `title`, `description` and `value` were already read from `el`.
func controlName(
    _ el: some NamedElement, role: String, title: String, description: String, value: String?
) -> String {
    if !title.isEmpty { return title }
    if !description.isEmpty { return description }
    switch role {
    case "text": return value ?? ""
    case "btn", "link", "item", "menu", "tab", "chk", "rad": return firstText(el, depth: 2) ?? ""
    case "edit", "combo":
        return el.text("AXPlaceholderValue") ?? el.element("AXTitleUIElement")?.text("AXValue") ?? ""
    default: return ""
    }
}
