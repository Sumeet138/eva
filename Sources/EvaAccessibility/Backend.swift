import ApplicationServices
import EvaCore
import Foundation

/// Leaves room under the engine's 4.5 second reply limit.
private let walkBudget = Duration.milliseconds(1800)
private let maxVisited = 2400

/// The attributes one read of an element fetches in a single round trip.
struct RawElement {
    /// Order must match `init`.
    private static let attributes = [
        "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXPosition", "AXSize",
        "AXEnabled", "AXFocused", "AXIdentifier", "AXSelected", "AXExpanded",
    ]
    private static let attributeNames = attributes as CFArray

    var role: String
    var subrole: String
    var title: String
    var description: String
    var value: CFTypeRef
    var rect: Rect?
    var enabled: Bool
    var focused: Bool
    var identifier: String
    var selected: Bool?
    var expanded: Bool?

    init?(_ el: AXUIElement) {
        let v = AX.getMany(el, Self.attributeNames)
        guard v.count == Self.attributes.count else { return nil }
        func string(_ i: Int) -> String { AX.asText(v[i]) ?? "" }
        role = string(0)
        subrole = string(1)
        title = string(2)
        description = string(3)
        value = v[4]
        if let origin = AX.asPoint(v[5]), let size = AX.asSize(v[6]) { rect = AX.rect(origin, size) }
        enabled = AX.asFlag(v[7]) ?? true
        focused = AX.asFlag(v[8]) ?? false
        let id = string(9)
        identifier = id.startsWith("_NS:") ? "" : id
        selected = AX.asFlag(v[10])
        expanded = AX.asFlag(v[11])
    }

    var number: Double? { AX.asDouble(value) ?? AX.asFlag(value).map { $0 ? 1 : 0 } }
    var isOn: Bool { number.map { $0 >= 1 } ?? false }
    var isSecure: Bool { subrole == "AXSecureTextField" }

    func name(of el: AXUIElement, role: String) -> String {
        controlName(
            LiveElement(el: el), role: role, title: title, description: description,
            value: isSecure ? nil : AX.asText(value))
    }
}

func shortRole(_ role: String, _ subrole: String) -> String {
    switch subrole {
    case "AXTabButton": return "tab"
    case "AXSwitch", "AXToggle": return "chk"
    default: break
    }
    switch role {
    case "AXButton", "AXMenuButton", "AXDisclosureTriangle", "AXColorWell": return "btn"
    case "AXTextField", "AXTextArea", "AXSearchField": return "edit"
    case "AXComboBox", "AXPopUpButton": return "combo"
    case "AXLink": return "link"
    case "AXCheckBox": return "chk"
    case "AXRadioButton": return "rad"
    case "AXTabGroup": return "tab"
    case "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem": return "menu"
    case "AXList", "AXTable", "AXGrid": return "list"
    case "AXOutline": return "tree"
    case "AXRow", "AXCell": return "item"
    case "AXStaticText", "AXHeading": return "text"
    case "AXImage": return "img"
    case "AXWebArea": return "doc"
    case "AXSlider", "AXIncrementor", "AXScrollBar": return "slider"
    case "AXWindow", "AXSheet", "AXDrawer": return "win"
    case "AXScrollArea", "AXSplitGroup", "AXLayoutArea": return "pane"
    case "AXGroup", "AXRadioGroup": return "group"
    case "AXToolbar": return "toolbar"
    default: return "custom"
    }
}

/// Short role for the names a targeted query may use.
func queryRole(_ role: String) -> String? {
    switch role.trimmed().asciiLowercased() {
    case "btn", "button": return "btn"
    case "edit", "input", "composer": return "edit"
    case "combo", "combobox": return "combo"
    case "link", "hyperlink": return "link"
    case "chk", "checkbox": return "chk"
    case "rad", "radio": return "rad"
    case "tab", "tabitem": return "tab"
    case "menu", "menuitem": return "menu"
    case "item", "listitem": return "item"
    case "doc", "document": return "doc"
    case "text": return "text"
    case "slider": return "slider"
    default: return nil
    }
}

func intersect(_ a: Rect, _ b: Rect) -> Rect {
    Rect(
        left: max(a.left, b.left), top: max(a.top, b.top),
        right: min(a.right, b.right), bottom: min(a.bottom, b.bottom))
}

func cleanNumber(_ n: Double) -> String {
    String(format: n.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f" : "%.2f", n)
}

private func describe(_ el: AXUIElement, _ raw: RawElement, id: String) -> UiNode {
    let role = shortRole(raw.role, raw.subrole)
    let secure = raw.isSecure
    var value = secure ? nil : AX.asText(raw.value)
    let name = raw.name(of: el, role: role)
    // Text without a label is its own name.
    if role == "text" && raw.title.isEmpty && raw.description.isEmpty { value = nil }
    if role == "slider" { value = raw.number.map(cleanNumber) }

    var actions: [UiAction] = []
    switch role {
    case "btn", "link", "menu", "combo": actions = [.invoke]
    case "chk": actions = [.invoke, .toggle]
    case "rad", "tab": if raw.role != "AXTabGroup" { actions = [.invoke, .select] }
    case "item": actions = [.select]
    case "edit": actions = [.value]
    // Web pages put click handlers on named groups, images and text.
    case "group", "img", "custom": if !name.isEmpty && AX.hasPress(el) { actions = [.invoke] }
    default: break
    }
    if raw.role == "AXComboBox" && role == "combo" { actions.append(.value) }
    if raw.expanded != nil || raw.role == "AXDisclosureTriangle" { actions.append(.expand) }

    var states: [String] = []
    if !raw.enabled { states.append("disabled") }
    if role == "chk" { states.append(raw.isOn ? "checked" : "unchecked") }
    if raw.selected == true || (["rad", "tab"].contains(role) && raw.isOn) { states.append("selected") }
    if let open = raw.expanded { states.append(open ? "expanded" : "collapsed") }

    let layer: UiLayer?
    switch raw.role {
    case "AXMenu", "AXMenuItem": layer = .menu
    case "AXSheet": layer = .dialog
    default: layer = nil
    }
    return UiNode(
        id: id, role: role, name: name, automationId: raw.identifier, value: value,
        state: states.isEmpty ? nil : states.joined(separator: ","), rect: raw.rect ?? Rect(), actions: actions,
        hasFocus: raw.focused, isEnabled: raw.enabled, layer: layer, isProtected: secure)
}

private func children(_ el: AXUIElement, role: String) -> [AXUIElement] {
    var visible: [AXUIElement] = []
    switch role {
    case "AXTable", "AXOutline": visible = AX.elements(el, "AXVisibleRows")
    case "AXList", "AXGrid": visible = AX.elements(el, "AXVisibleChildren")
    default: break
    }
    return visible.isEmpty ? AX.elementsCapped(el, "AXChildren", max: 400) : visible
}

/// One bounded pass over an accessibility tree.
private struct Walk {
    var nodes: [UiNode] = []
    /// The element behind each entry of `nodes`.
    var elements: [AXUIElement] = []
    /// `nil` keeps every node worth showing.
    var filter: NodeFilter?
    let maxNodes: Int
    var visited = 0
    let deadline = ContinuousClock.now + walkBudget

    var exhausted: Bool {
        nodes.count >= maxNodes || visited >= maxVisited || ContinuousClock.now >= deadline
    }

    private var nextId: String { "e\(nodes.count + 1)" }

    private mutating func add(_ node: UiNode, _ el: AXUIElement) {
        guard filter?.admit(node, nodes) ?? true else { return }
        nodes.append(node)
        elements.append(el)
    }

    mutating func visit(_ el: AXUIElement, clip outer: Rect, inWeb: Bool = false, depth: Int = 0) {
        if depth > 60 || exhausted { return }
        visited += 1
        guard let raw = RawElement(el) else { return }
        // Open menus may extend past their window.
        var clip = raw.role == "AXMenu" ? Rect() : outer

        var leaf = ["AXStaticText", "AXImage", "AXSlider", "AXScrollBar", "AXValueIndicator"].contains(raw.role)
        if let rect = raw.rect, rect.width >= 2, rect.height >= 2 {
            if !rectIntersectsViewport(rect, clip) { return }
            let node = describe(el, raw, id: nextId)
            // Children of a labelled control only repeat its label. Web rows hold real controls.
            switch node.role {
            case "btn", "link", "chk", "rad", "tab": if !node.name.isEmpty { leaf = true }
            case "item": if !node.name.isEmpty && !inWeb { leaf = true }
            case "edit": leaf = true
            default: break
            }
            if isWorthShowing(node) { add(node, el) }
            if ["AXScrollArea", "AXWebArea"].contains(raw.role) && !clip.isEmpty { clip = intersect(clip, rect) }
        }
        if leaf { return }
        for child in children(el, role: raw.role) {
            visit(child, clip: clip, inWeb: inWeb || raw.role == "AXWebArea", depth: depth + 1)
        }
    }

    /// Either the menus that are open now, with their items, or the titles of the closed ones.
    mutating func visitMenuBar(_ app: AXUIElement, open: Bool) {
        guard let bar = AX.element(app, "AXMenuBar") else { return }
        // The first entry is the system-wide Apple menu.
        for item in AX.elementsCapped(bar, "AXChildren", max: 24).dropFirst()
        where (AX.flag(item, "AXSelected") == true) == open {
            if open { visit(item, clip: Rect()) } else { addClosedMenu(item) }
        }
    }

    /// Lists a closed menu by title only. Its items exist but are not on screen.
    private mutating func addClosedMenu(_ item: AXUIElement) {
        guard !exhausted, let raw = RawElement(item), let rect = raw.rect, !rect.isEmpty else { return }
        let node = describe(item, raw, id: nextId)
        if !node.name.isEmpty { add(node, item) }
    }
}

/// macOS Accessibility backend. Lives on the engine's worker queue.
final class Backend: @unchecked Sendable {
    private var elements: [String: (el: AXUIElement, rect: Rect)] = [:]
    private var woken = Set<pid_t>()
    /// Windows of these apps are never read.
    var excludedApps: [String] = []

    private func requireAccess() throws {
        if !AX.trusted() { throw EvaError(AX.accessHelp) }
    }

    /// Chromium and Electron build their accessibility tree only after a client asks for it.
    private func wake(_ app: AXUIElement, pid: pid_t, processName: String) {
        if woken.count > 64 { woken.removeAll() }
        guard woken.insert(pid).inserted else { return }
        let electron = AX.setFlag(app, "AXManualAccessibility", true)
        let chromium = isBrowserProcess(processName)
            && !["Safari", "Firefox", "Orion", "Zen"].contains(processName)
            && AX.setFlag(app, "AXEnhancedUserInterface", true)
        if electron || chromium { Thread.sleep(forTimeInterval: 0.25) }
    }

    /// `hwnd` nil captures the foreground window. `observeOnly` leaves the ID bindings untouched.
    func snapshot(hwnd: Int?, maxNodes: Int, observeOnly: Bool) throws -> UiSnapshot {
        let start = ContinuousClock.now
        try requireAccess()
        let openWindows = enumerateVisibleWindows()
        func done(_ window: WindowInfo, _ tabs: [BrowserTab] = [], _ nodes: [UiNode] = []) -> UiSnapshot {
            UiSnapshot(
                window: window, openWindows: openWindows, browserTabs: tabs, nodes: nodes,
                capturedMs: UInt64((ContinuousClock.now - start) / .milliseconds(1)),
                isSparse: nodes.lazy.filter(\.isInteractive).count < 3
            ).withholding(excludedApps)
        }
        guard case (var win, let element)? = ScreenWindow.target(hwnd) else { return done(WindowInfo()) }
        if let title = element.flatMap({ AX.text($0, "AXTitle") }) { win.title = title }
        if win.info(isForeground: true).isExcluded(by: excludedApps) {
            if !observeOnly { elements.removeAll() }
            return done(win.info(isForeground: true))
        }
        if isZeroUiaGpuProcess(win.owner) { return done(win.info(isForeground: true)) }

        let app = AX.app(win.pid)
        wake(app, pid: win.pid, processName: win.owner)

        var walk = Walk(filter: NodeFilter(maxNodes: maxNodes), maxNodes: maxNodes)
        walk.visitMenuBar(app, open: true)
        if let element {
            for child in children(element, role: "AXWindow") { walk.visit(child, clip: win.rect) }
        }
        walk.visitMenuBar(app, open: false)
        if !observeOnly {
            elements.removeAll()
            for (node, el) in zip(walk.nodes, walk.elements) { elements[node.id] = (el, node.rect) }
        }

        var tabs: [BrowserTab] = []
        if let element, isBrowserProcess(win.owner) {
            tabs = browserTabs(element, hwnd: win.id, processName: win.owner).map(\.tab)
        }
        return done(win.info(isForeground: true), tabs, walk.nodes)
    }

    func queryFocused() throws -> UiNode? {
        try requireAccess()
        if let front = foregroundWindow(), front.isExcluded(by: excludedApps) { return nil }
        guard let pid = AX.focusedAppPid(),
              let el = AX.element(AX.app(pid), "AXFocusedUIElement"),
              let raw = RawElement(el)
        else { return nil }
        let node = describe(el, raw, id: "qf0")
        if node.rect.isEmpty { return nil }
        elements[node.id] = (el, node.rect)
        return node
    }

    private typealias Found = [(node: UiNode, el: AXUIElement)]

    /// Visible controls of a window (`0` is the foreground one), without the snapshot's node budget.
    private func controls(of hwnd: Int) throws -> Found {
        try requireAccess()
        guard case (var win, let element?)? = ScreenWindow.target(hwnd == 0 ? nil : hwnd),
              !isZeroUiaGpuProcess(win.owner)
        else { return [] }
        if let title = AX.text(element, "AXTitle") { win.title = title }
        if win.info(isForeground: false).isExcluded(by: excludedApps) { return [] }
        return collect(children(element, role: "AXWindow"), clip: win.rect)
    }

    private func collect(_ roots: [AXUIElement], clip: Rect) -> Found {
        var walk = Walk(filter: nil, maxNodes: maxVisited)
        for root in roots { walk.visit(root, clip: clip) }
        return zip(walk.nodes, walk.elements).map { ($0, $1) }
    }

    /// Gives query results their own IDs, so they never replace the snapshot's.
    private func bind(_ prefix: String, _ found: Found, limit: Int) -> [UiNode] {
        found.prefix(max(limit, 1)).enumerated().map { i, entry in
            var node = entry.node
            node.id = "\(prefix)\(i + 1)"
            elements[node.id] = (entry.el, node.rect)
            return node
        }
    }

    func queryControls(hwnd: Int, roles: [String], nameHint: String?, limit: Int) throws -> [UiNode] {
        let roles = roles.compactMap(queryRole)
        let hint = nameHint?.trimmed().lowercased() ?? ""
        let found = try controls(of: hwnd).filter { node, _ in
            guard roles.isEmpty || roles.contains(node.role) else { return false }
            return hint.isEmpty || node.hasFocus
                || [node.name, node.automationId, node.value ?? ""].contains { $0.lowercased().containsText(hint) }
        }
        return bind("q", found, limit: limit)
    }

    func queryRegion(hwnd: Int, region: Rect, limit: Int) throws -> [UiNode] {
        if region.isEmpty { return [] }
        let found = try controls(of: hwnd).filter { $0.node.rect.intersects(region) }
        // The innermost control under the point comes first. Ties keep tree order.
        let sorted = found.enumerated().sorted { a, b in
            func key(_ e: (offset: Int, element: Found.Element)) -> (Int, Int, Int) {
                (e.element.node.isInteractive ? 0 : 1, e.element.node.rect.area, e.offset)
            }
            return key(a) < key(b)
        }
        return bind("l", sorted.map(\.element), limit: limit)
    }

    func expandSubtree(_ id: String, limit: Int) throws -> [UiNode] {
        let el = try cached(id).el
        return bind("s", collect(children(el, role: AX.text(el, "AXRole") ?? ""), clip: Rect()), limit: limit)
    }

    private func cached(_ id: String) throws -> (el: AXUIElement, center: (x: Int, y: Int)) {
        guard let (el, rect) = elements[id] else { throw EvaError("element '\(id)' not in latest UI snapshot") }
        return (el, rect.center)
    }

    func readTextRows(_ id: String) throws -> [String] {
        guard let root = elements[id]?.el else { throw EvaError("Text container is no longer available") }
        let deadline = ContinuousClock.now + walkBudget
        var rows: [String] = []
        var stack = [root]
        while let el = stack.popLast(), rows.count < 640, ContinuousClock.now < deadline {
            if AX.text(el, "AXRole") == "AXStaticText" {
                if let text = AX.text(el, "AXValue"), text.utf8.count <= 96 { rows.append(text) }
            } else {
                stack += AX.elementsCapped(el, "AXChildren", max: 640).reversed()
            }
        }
        return rows
    }

    func listBrowserTabs(hwnd: Int) throws -> [BrowserTab] { try tabs(of: hwnd).map(\.tab) }

    private func tabs(of hwnd: Int) throws -> [(tab: BrowserTab, el: AXUIElement)] {
        try requireAccess()
        guard let win = ScreenWindow.find(hwnd), let el = win.element else { return [] }
        return browserTabs(el, hwnd: hwnd, processName: win.owner).filter {
            !isExcludedApp(excludedApps, processName: win.owner, windowTitle: $0.tab.title)
        }
    }

    func activateBrowserTab(hwnd: Int, queries: [String]) throws -> BrowserTab? {
        var best: (score: Int, tab: BrowserTab, el: AXUIElement)?
        for (tab, el) in try tabs(of: hwnd) {
            let score = scoreBrowserTabMatch(tab.title, queries)
            if score > best?.score ?? 0 { best = (score, tab, el) }
        }
        guard let (_, tab, el) = best else { return nil }
        if tab.isSelected || AX.pressed(el) { return tab }
        throw EvaError("Matched browser tab '\(tab.title)' but could not activate it")
    }

    // MARK: Actions

    func invoke(_ id: String) throws -> UiaActionResult {
        let (el, center) = try cached(id)
        switch AX.perform(el, "AXPress") {
        case .success:
            return UiaActionResult(usedPattern: true, message: "Invoked \(id) via AXPress", center: center)
        // A press that opens a modal dialog does not return before the call times out.
        case .cannotComplete:
            return UiaActionResult(
                usedPattern: true, message: "Dispatched \(id) via AXPress (dialog/async)", center: center)
        default:
            if AX.setFlag(el, "AXSelected", true) {
                return UiaActionResult(usedPattern: true, message: "Selected \(id)", center: center)
            }
            return UiaActionResult(
                usedPattern: false, message: "Element \(id) has no press action; use coordinate click", center: center)
        }
    }

    func setValue(_ id: String, _ value: String) throws -> UiaActionResult {
        let (el, center) = try cached(id)
        AX.setFlag(el, "AXFocused", true)
        // Some fields accept the call and ignore it, so read the value back.
        let ok = AX.set(el, "AXValue", value as CFString) && (AX.text(el, "AXValue") ?? "") == value.trimmed()
        return UiaActionResult(
            usedPattern: ok,
            message: ok
                ? "Set value on \(id) via AXValue" : "Focused \(id) (AXValue unavailable; use keyboard typing)",
            center: center)
    }

    func toggle(_ id: String) throws -> UiaActionResult {
        let (el, center) = try cached(id)
        let ok = AX.pressed(el)
        return UiaActionResult(
            usedPattern: ok, message: ok ? "Toggled \(id)" : "Toggle unavailable on \(id)", center: center)
    }

    func select(_ id: String) throws -> UiaActionResult {
        let (el, center) = try cached(id)
        let ok = AX.setFlag(el, "AXSelected", true) || AX.pressed(el)
        return UiaActionResult(
            usedPattern: ok, message: ok ? "Selected \(id)" : "Selection unavailable on \(id)", center: center)
    }

    func expand(_ id: String, _ expand: Bool) throws -> UiaActionResult {
        let (el, center) = try cached(id)
        let open = AX.flag(el, "AXExpanded") ?? AX.get(el, "AXValue").flatMap(AX.asInt).map { $0 != 0 }
        let ok = open == expand || AX.setFlag(el, "AXExpanded", expand) || AX.pressed(el)
        return UiaActionResult(
            usedPattern: ok,
            message: ok ? "\(expand ? "Expanded" : "Collapsed") \(id)" : "Expand unavailable on \(id)",
            center: center)
    }

    func focus(_ id: String) throws -> UiaActionResult {
        let (el, center) = try cached(id)
        guard AX.setFlag(el, "AXFocused", true) else { throw EvaError("Could not focus typing target") }
        return UiaActionResult(usedPattern: true, message: "Focused \(id)", center: center)
    }

    /// Accessibility has no page scroll. The caller falls back to the wheel.
    func scroll(_ id: String, direction _: String) throws -> UiaActionResult {
        UiaActionResult(
            usedPattern: false, message: "Direct scroll unavailable on \(id)", center: try cached(id).center)
    }

    func verifyTarget(
        _ id: String, expectedRole: String, expectedName: String, expectedRect: Rect
    ) -> TargetVerification {
        guard let el = elements[id]?.el else { return .notCached }
        guard let raw = RawElement(el) else {
            return .staleTarget(reason: "element '\(id)' is no longer alive in Accessibility")
        }
        let role = shortRole(raw.role, raw.subrole)
        let name = raw.name(of: el, role: role)
        let rect = raw.rect ?? Rect()
        return verifyLiveTarget(
            expectedRole: expectedRole, expectedName: expectedName, expectedRect: expectedRect,
            liveRole: role, liveName: name, liveRect: rect,
            liveEnabled: raw.enabled, liveOffscreen: rect.isEmpty,
            isProtected: raw.isSecure
                || (role == "edit" && name.asciiLowercased().containsText("password")))
    }
}

/// Tab strip only: page content is skipped, so this stays fast on large pages.
private func browserTabs(
    _ window: AXUIElement, hwnd: Int, processName: String
) -> [(tab: BrowserTab, el: AXUIElement)] {
    var visited = 0
    var found: [AXUIElement] = []
    func walk(_ el: AXUIElement, depth: Int) {
        if depth > 10 || visited > 220 || found.count >= 48 { return }
        visited += 1
        for child in AX.elementsCapped(el, "AXChildren", max: 80) {
            if AX.text(child, "AXSubrole") == "AXTabButton" {
                found.append(child)
                continue
            }
            switch AX.text(child, "AXRole") {
            case "AXGroup", "AXTabGroup", "AXToolbar", "AXSplitGroup", "AXScrollArea", "AXList", "AXOutline":
                walk(child, depth: depth + 1)
            default: break
            }
        }
    }
    walk(window, depth: 0)
    return found.compactMap { el in
        guard let title = AX.text(el, "AXTitle") ?? AX.text(el, "AXDescription"),
              !title.equalsIgnoringASCIICase("New Tab")
        else { return nil }
        let on = AX.get(el, "AXValue").map { AX.asInt($0) == 1 || AX.asFlag($0) == true } ?? false
        let isSelected = on || AX.flag(el, "AXSelected") == true
        return (BrowserTab(title: title, isSelected: isSelected, hwnd: hwnd, processName: processName), el)
    }
}
