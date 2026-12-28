import EvaCore
import Foundation

/// Screen rectangle in global points with a top-left origin.
public struct Rect: Codable, Hashable, Sendable {
    public var left: Int
    public var top: Int
    public var right: Int
    public var bottom: Int

    public init(left: Int = 0, top: Int = 0, right: Int = 0, bottom: Int = 0) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public var width: Int { max(right - left, 0) }
    public var height: Int { max(bottom - top, 0) }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var center: (x: Int, y: Int) { ((left + right) / 2, (top + bottom) / 2) }
    public var area: Int { width * height }

    public func containsPoint(_ x: Int, _ y: Int) -> Bool {
        !isEmpty && x >= left && x <= right && y >= top && y <= bottom
    }

    public func intersects(_ other: Rect) -> Bool {
        !isEmpty && !other.isEmpty
            && left <= other.right && right >= other.left
            && top <= other.bottom && bottom >= other.top
    }
}

public struct WindowInfo: Codable, Equatable, Sendable {
    /// The CGWindowID.
    public var hwnd: Int
    public var title: String
    public var processName: String
    /// Always empty on macOS.
    public var className: String
    public var rect: Rect
    public var isMinimized: Bool
    public var isMaximized: Bool
    public var isForeground: Bool

    public init(
        hwnd: Int = 0, title: String = "", processName: String = "", className: String = "", rect: Rect = Rect(),
        isMinimized: Bool = false, isMaximized: Bool = false, isForeground: Bool = false
    ) {
        self.hwnd = hwnd
        self.title = title
        self.processName = processName
        self.className = className
        self.rect = rect
        self.isMinimized = isMinimized
        self.isMaximized = isMaximized
        self.isForeground = isForeground
    }

    private enum CodingKeys: String, CodingKey {
        case hwnd, title, rect
        case processName = "process_name"
        case className = "class_name"
        case isMinimized = "is_minimized"
        case isMaximized = "is_maximized"
        case isForeground = "is_foreground"
    }
}

public enum UiAction: String, Codable, Sendable {
    case invoke, value, toggle, select, expand, scroll

    public var shortTag: String {
        switch self {
        case .invoke: return "inv"
        case .value: return "val"
        case .toggle: return "tog"
        case .select: return "sel"
        case .expand: return "exp"
        case .scroll: return "scr"
        }
    }
}

public enum UiLayer: String, Codable, CaseIterable, Comparable, Sendable {
    // Topmost first: the prompt lists layers in this order.
    case menu, popover, sheet, dialog

    public var tag: String { rawValue }

    private var order: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (a: UiLayer, b: UiLayer) -> Bool { a.order < b.order }
}

/// Result of re-verifying a target right before clicking.
public enum TargetVerification: Equatable, Sendable {
    case matched(center: (x: Int, y: Int))
    case staleTarget(reason: String)
    case protectedField(name: String)
    /// The element was not bound to a live accessibility handle (e.g. synthetic replay snapshot).
    case notCached

    public static func == (a: TargetVerification, b: TargetVerification) -> Bool {
        switch (a, b) {
        case (.matched(let x), .matched(let y)): return x == y
        case (.staleTarget(let x), .staleTarget(let y)): return x == y
        case (.protectedField(let x), .protectedField(let y)): return x == y
        case (.notCached, .notCached): return true
        default: return false
        }
    }
}

/// Checks whether a live element still matches the planned click target.
/// Catches moving/reordering lists, role changes, disabled/offscreen shifts, and
/// targets that morphed into a destructive action (e.g. Delete/Send/Pay).
public func verifyLiveTarget(
    expectedRole: String, expectedName: String, expectedRect: Rect,
    liveRole: String, liveName: String, liveRect: Rect,
    liveEnabled: Bool, liveOffscreen: Bool, isProtected: Bool
) -> TargetVerification {
    if isProtected { return .protectedField(name: liveName) }
    if liveOffscreen || liveRect.isEmpty { return .staleTarget(reason: "target moved offscreen") }
    if !liveEnabled { return .staleTarget(reason: "target became disabled") }
    if !expectedRole.isEmpty && !liveRole.equalsIgnoringASCIICase(expectedRole) {
        return .staleTarget(reason: "target role changed from '\(expectedRole)' to '\(liveRole)'")
    }
    let expected = expectedName.trimmed()
    let live = liveName.trimmed()
    if !expected.isEmpty && !live.equalsIgnoringASCIICase(expected) {
        let low = live.asciiLowercased()
        let destructive = ["delete", "remove", "erase", "format", "send", "pay", "buy", "submit"]
            .contains { low.containsText($0) }
        let suffix = destructive ? " (destructive label!)" : ""
        return .staleTarget(reason: "target label changed from '\(expected)' to '\(live)'\(suffix)")
    }
    if !expectedRect.isEmpty {
        let (ex, ey) = expectedRect.center
        let (lx, ly) = liveRect.center
        if (ex - lx) * (ex - lx) + (ey - ly) * (ey - ly) > 64 * 64 {
            return .staleTarget(reason: "target moved from (\(ex),\(ey)) to (\(lx),\(ly))")
        }
    }
    return .matched(center: liveRect.center)
}

public struct UiNode: Codable, Equatable, Sendable {
    public var id: String
    public var role: String
    public var name: String
    public var automationId: String
    public var value: String?
    public var state: String?
    public var rect: Rect
    public var actions: [UiAction]
    public var hasFocus: Bool
    public var isEnabled: Bool
    /// Overlay layer (`menu`, `popover`, `sheet`, `dialog`) when the element sits above the main view.
    public var layer: UiLayer?
    /// Accessibility tooltip / help text for disambiguating unnamed icon buttons.
    public var help: String?
    /// Nearest named ancestor container for unnamed controls.
    public var ancestor: String?
    /// Title of the enclosing dialog/sheet when applicable.
    public var dialogTitle: String?
    /// True when the control is a password or protected credential field.
    public var isProtected: Bool
    /// Windows only, never written to JSON.
    public var runtimeId: [Int]

    public init(
        id: String = "", role: String = "", name: String = "", automationId: String = "", value: String? = nil,
        state: String? = nil, rect: Rect = Rect(), actions: [UiAction] = [], hasFocus: Bool = false,
        isEnabled: Bool = false, layer: UiLayer? = nil, help: String? = nil, ancestor: String? = nil,
        dialogTitle: String? = nil, isProtected: Bool = false, runtimeId: [Int] = []
    ) {
        self.id = id
        self.role = role
        self.name = name
        self.automationId = automationId
        self.value = value
        self.state = state
        self.rect = rect
        self.actions = actions
        self.hasFocus = hasFocus
        self.isEnabled = isEnabled
        self.layer = layer
        self.help = help
        self.ancestor = ancestor
        self.dialogTitle = dialogTitle
        self.isProtected = isProtected
        self.runtimeId = runtimeId
    }

    public var isInteractive: Bool {
        if !actions.isEmpty { return true }
        switch role {
        case "btn", "edit", "link", "chk", "rad", "tab", "menu", "item", "combo", "slider": return true
        default: return false
        }
    }

    public var center: (x: Int, y: Int) { rect.center }

    public var fingerprint: String { "\(role)|\(name.trimmed())|\(automationId.trimmed())" }

    private enum CodingKeys: String, CodingKey {
        case id, role, name, value, state, rect, actions, layer, help, ancestor
        case automationId = "automation_id"
        case hasFocus = "has_focus"
        case isEnabled = "is_enabled"
        case dialogTitle = "dialog_title"
        case isProtected = "is_protected"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            role: try c.decode(String.self, forKey: .role),
            name: try c.decode(String.self, forKey: .name),
            automationId: try c.decode(.automationId, default: ""),
            value: try c.decodeIfPresent(String.self, forKey: .value),
            state: try c.decodeIfPresent(String.self, forKey: .state),
            rect: try c.decode(Rect.self, forKey: .rect),
            actions: try c.decode([UiAction].self, forKey: .actions),
            hasFocus: try c.decode(.hasFocus, default: false),
            isEnabled: try c.decode(.isEnabled, default: false),
            layer: try c.decodeIfPresent(UiLayer.self, forKey: .layer),
            help: try c.decodeIfPresent(String.self, forKey: .help),
            ancestor: try c.decodeIfPresent(String.self, forKey: .ancestor),
            dialogTitle: try c.decodeIfPresent(String.self, forKey: .dialogTitle),
            isProtected: try c.decode(.isProtected, default: false))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(name, forKey: .name)
        if !automationId.isEmpty { try c.encode(automationId, forKey: .automationId) }
        try c.encodeIfPresent(value, forKey: .value)
        try c.encodeIfPresent(state, forKey: .state)
        try c.encode(rect, forKey: .rect)
        try c.encode(actions, forKey: .actions)
        try c.encode(hasFocus, forKey: .hasFocus)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encodeIfPresent(layer, forKey: .layer)
        try c.encodeIfPresent(help, forKey: .help)
        try c.encodeIfPresent(ancestor, forKey: .ancestor)
        try c.encodeIfPresent(dialogTitle, forKey: .dialogTitle)
        try c.encode(isProtected, forKey: .isProtected)
    }
}

public struct BrowserTab: Codable, Equatable, Sendable {
    public var title: String
    public var isSelected: Bool
    public var hwnd: Int
    public var processName: String

    public init(title: String = "", isSelected: Bool = false, hwnd: Int = 0, processName: String = "") {
        self.title = title
        self.isSelected = isSelected
        self.hwnd = hwnd
        self.processName = processName
    }

    private enum CodingKeys: String, CodingKey {
        case title, hwnd
        case isSelected = "is_selected"
        case processName = "process_name"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        isSelected = try c.decode(.isSelected, default: false)
        hwnd = try c.decode(.hwnd, default: 0)
        processName = try c.decode(.processName, default: "")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .title)
        try c.encode(isSelected, forKey: .isSelected)
        try c.encode(hwnd, forKey: .hwnd)
        if !processName.isEmpty { try c.encode(processName, forKey: .processName) }
    }
}

public struct UiSnapshot: Codable, Equatable, Sendable {
    public var window: WindowInfo
    public var openWindows: [WindowInfo]
    public var browserTabs: [BrowserTab]
    public var nodes: [UiNode]
    public var capturedMs: UInt64
    public var isSparse: Bool
    /// True when the foreground window matched `[privacy] excluded_apps` and was withheld.
    public var isExcludedWindow: Bool

    public init(
        window: WindowInfo = WindowInfo(), openWindows: [WindowInfo] = [], browserTabs: [BrowserTab] = [],
        nodes: [UiNode] = [], capturedMs: UInt64 = 0, isSparse: Bool = false, isExcludedWindow: Bool = false
    ) {
        self.window = window
        self.openWindows = openWindows
        self.browserTabs = browserTabs
        self.nodes = nodes
        self.capturedMs = capturedMs
        self.isSparse = isSparse
        self.isExcludedWindow = isExcludedWindow
    }

    private enum CodingKeys: String, CodingKey {
        case window, nodes
        case openWindows = "open_windows"
        case browserTabs = "browser_tabs"
        case capturedMs = "captured_ms"
        case isSparse = "is_sparse"
        case isExcludedWindow = "is_excluded_window"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        window = try c.decode(WindowInfo.self, forKey: .window)
        openWindows = try c.decode([WindowInfo].self, forKey: .openWindows)
        browserTabs = try c.decode(.browserTabs, default: [])
        nodes = try c.decode([UiNode].self, forKey: .nodes)
        capturedMs = try c.decode(UInt64.self, forKey: .capturedMs)
        isSparse = try c.decode(Bool.self, forKey: .isSparse)
        isExcludedWindow = try c.decode(.isExcludedWindow, default: false)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(window, forKey: .window)
        try c.encode(openWindows, forKey: .openWindows)
        if !browserTabs.isEmpty { try c.encode(browserTabs, forKey: .browserTabs) }
        try c.encode(nodes, forKey: .nodes)
        try c.encode(capturedMs, forKey: .capturedMs)
        try c.encode(isSparse, forKey: .isSparse)
        try c.encode(isExcludedWindow, forKey: .isExcludedWindow)
    }

    // MARK: Prompt

    /// Renders an ultra-compact, high-signal DOM representation (<500 tokens target).
    /// Active overlay layers (`menu`, `popover`, `sheet`, `dialog`) are emitted FIRST so
    /// low-reasoning models target popups instead of same-named controls behind them.
    public func toCompactPrompt(maxNodes: Int) -> String {
        if isExcludedWindow {
            return "WIN: [EXCLUDED PRIVACY APP] — \(excludedWindowNotice)\n"
        }
        let r = window.rect
        var out = "WIN: \"\(truncateStr(window.title, 70))\" (\(window.processName)) "
            + "[\(r.left),\(r.top)..\(r.right),\(r.bottom)]\n"

        let titles = openWindows.lazy.filter { !isSelfWindow($0) }.prefix(8).map { w -> String in
            let proc = String(
                w.processName.strippingSuffix(".exe") ?? w.processName.strippingSuffix(".EXE") ?? w.processName[...])
            if !proc.isEmpty && !w.title.asciiLowercased().containsText(proc.asciiLowercased()) {
                return "\"\(truncateStr(w.title, 30)) (\(proc))\""
            }
            return "\"\(truncateStr(w.title, 34))\""
        }
        if !titles.isEmpty { out += "OPEN: [\(titles.joined(separator: ", "))]\n" }

        if !browserTabs.isEmpty {
            let labels = browserTabs.prefix(12).map { t in
                "\"\(t.isSelected ? "*ACTIVE* " : "")\(truncateStr(t.title, 34))\""
            }
            out += "TABS: [\(labels.joined(separator: ", "))]\n"
        }

        let interactive = nodes.lazy.filter(\.isInteractive).count
        out += "UI (\(nodes.count) nodes, \(interactive) interactive, \(capturedMs)ms):\n"

        let limit = max(maxNodes, 0)
        let ordered = (UiLayer.allCases.map(Optional.some) + [nil]).flatMap { layer in
            nodes.filter { $0.layer == layer }
        }
        for node in ordered.prefix(limit) { out += node.promptLine }
        if nodes.count > limit { out += "... (+\(nodes.count - limit) more)\n" }

        if isSparse {
            out += "[Note: UIA tree is sparse on this window; call screenshot(resolution=\"480p\") or \"720p\" if you need visual inspection.]\n"
        }
        return out
    }

    /// Computes a concise structural diff from a previous snapshot for real-time DOM-change steering.
    public func diff(from prev: UiSnapshot) -> String? {
        var lines: [String] = []
        if window.hwnd != prev.window.hwnd || window.title != prev.window.title {
            lines.append("~ window changed: \"\(truncateStr(window.title, 60))\" (\(window.processName))")
        }

        let before = Dictionary(prev.nodes.map { ($0.fingerprint, $0) }) { $1 }
        var current = Set<String>()
        var added: [String] = []
        var changed: [String] = []
        for node in nodes {
            let fingerprint = node.fingerprint
            current.insert(fingerprint)
            let label = "\(node.id) \(node.role) \"\(truncateStr(node.name, 32))\""
            if let old = before[fingerprint] {
                if !node.isProtected && node.value != old.value {
                    if let v = node.value { changed.append("~ \(label) val=\"\(truncateStr(v, 32))\"") }
                } else if node.state != old.state {
                    if let s = node.state { changed.append("~ \(label) (\(s))") }
                } else if node.hasFocus && !old.hasFocus {
                    changed.append("~ focused \(label)")
                }
            } else if node.isInteractive || !node.name.isEmpty {
                added.append("+ \(node.id) \(node.role) \"\(truncateStr(node.name, 96))\"")
            }
        }
        lines += added.prefix(6)
        lines += changed.prefix(4)

        let removed = prev.nodes.lazy.filter { !current.contains($0.fingerprint) }.count
        if removed >= 2 && lines.isEmpty { lines.append("- \(removed) elements disappeared") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    public func findNode(id: String?, name: String?) -> UiNode? {
        if let id = id?.trimmed(), let node = nodes.first(where: { $0.id.equalsIgnoringASCIICase(id) }) {
            // Models sometimes pair the right name with a neighbour's ID. Trust the name when
            // it is exactly one other control's.
            if let name = name?.trimmed(), !name.isEmpty, !name.equalsIgnoringASCIICase(node.name) {
                let named = nodes.lazy.filter { $0.isInteractive && $0.name.equalsIgnoringASCIICase(name) }.prefix(2)
                if named.count == 1 { return named.first }
            }
            return node
        }
        guard let q = name?.trimmed().asciiLowercased(), !q.isEmpty else { return nil }
        // Prefer exact match on interactive node, then any exact match, then contains.
        if let n = nodes.first(where: { $0.isInteractive && $0.name.equalsIgnoringASCIICase(q) }) { return n }
        if let n = nodes.first(where: {
            $0.name.equalsIgnoringASCIICase(q) || $0.automationId.equalsIgnoringASCIICase(q)
        }) { return n }
        // A stale ID means the window changed, and "1" is part of many names. Guessing in
        // either case can click something in the wrong app.
        if id?.trimmed().isEmpty == false || q.scalarCount < 3 { return nil }
        return nodes.first { $0.isInteractive && $0.name.asciiLowercased().containsText(q) }
            ?? nodes.first { $0.name.asciiLowercased().containsText(q) }
    }
}

extension UiNode {
    fileprivate var promptLine: String {
        var line = layer.map { "[\($0.tag)] " } ?? ""
        line += "\(id) \(role) "
        let nameLimit = ["text", "item", "link", "edit"].contains(role) ? 120 : 64
        if !name.isEmpty {
            line += "\"\(truncateStr(name, nameLimit))\""
        } else if !automationId.isEmpty {
            line += "#\(truncateStr(automationId, 36))"
        } else {
            line += "\"\""
        }
        if name.scalarCount <= 2 {
            if let help, !help.isEmpty, !help.equalsIgnoringASCIICase(name) {
                line += " help=\"\(truncateStr(help, 48))\""
            }
            if let ancestor, !ancestor.isEmpty { line += " in=\"\(truncateStr(ancestor, 36))\"" }
        }
        if let dialogTitle, !dialogTitle.isEmpty { line += " dlg=\"\(truncateStr(dialogTitle, 36))\"" }
        if isProtected {
            line += " val=\"[PROTECTED]\""
        } else if let value, !value.isEmpty, value != name {
            line += " val=\"\(truncateStr(value, 64))\""
        }
        if let state { line += " (\(state))" }
        if hasFocus { line += " *FOCUS*" }
        line += " @(\(center.x),\(center.y))"
        if !actions.isEmpty { line += " [\(actions.map(\.shortTag).joined(separator: ","))]" }
        return line + "\n"
    }
}

/// Replaces control characters with spaces, trims, and cuts to `maxChars` with a final `…`.
public func truncateStr(_ s: String, _ maxChars: Int) -> String {
    var cleaned = String.UnicodeScalarView()
    for c in s.unicodeScalars { cleaned.append(c.properties.generalCategory == .control ? " " : c) }
    let trimmed = String(cleaned).trimmed()
    return trimmed.scalarCount <= maxChars ? trimmed : trimmed.scalarPrefix(max(maxChars - 1, 0)) + "…"
}

extension KeyedDecodingContainer {
    /// The default applies only when the key is missing.
    func decode<T: Decodable>(_ key: Key, default value: @autoclosure () -> T) throws -> T {
        contains(key) ? try decode(T.self, forKey: key) : value()
    }
}
