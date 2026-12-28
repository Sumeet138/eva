// Where typed text may go.

import EvaAccessibility
import EvaCore

enum FieldKind { case search, message, other }

func isTextField(_ node: UiNode) -> Bool { node.role == "edit" || node.role == "combo" }

private let searchWords = [
    "search", "find", "address", "url", "filter", "look up", "lookup", "omnibox", "go to", "поиск", "найти", "искать",
]
private let messageWords = [
    "message", "comment", "reply", "compose", "write a", "write some", "type to ", "caption", "what's on your mind",
    "what's happening", "what’s happening", "new post", "add a post", "tweet", "email body", "imessage", "chat with",
    "сообщени", "комментар", "ответить",
]

private func mentions(_ node: UiNode, _ words: [String]) -> Bool {
    // Not the value: that is what somebody typed.
    [node.name, node.automationId, node.help ?? ""].contains { text in
        let low = text.lowercased()
        return words.contains { low.containsText($0) }
    }
}

func fieldKind(_ node: UiNode) -> FieldKind {
    // "Search messages" is a search field.
    mentions(node, searchWords) ? .search : mentions(node, messageWords) || node.name.trimmed() == "Aa" ? .message : .other
}

/// What the request says about typing.
struct TypingIntent: Equatable, Sendable {
    var searches = false
    /// The user asked to write, fill in or send something.
    var writes = false
    var query: [String] = []

    private static let search: Set<String> = [
        "search", "find", "google", "lookup", "searching", "найди", "поищи", "ищи", "найти", "поиск", "загугли",
    ]
    private static let write: Set<String> = [
        "type", "write", "message", "reply", "respond", "answer", "send", "say", "tell", "text", "comment", "email",
        "mail", "note", "draft", "fill", "enter", "paste", "compose", "post", "dm", "tweet", "caption", "ask",
        "texting", "chatting", "replying", "talking", "напиши", "отправь", "ответь", "введи",
        "напечатай", "вставь", "скажи", "спроси", "заполни",
    ]
    /// Before a noun: "in the message", "his text".
    private static let articles: Set<String> = [
        "the", "a", "an", "in", "into", "my", "his", "her", "their", "this", "that", "of", "for", "on", "from", "your",
        "not",
    ]

    init(_ goal: String) {
        let words = Self.words(goal)
        for (i, word) in words.enumerated() {
            let before = i > 0 ? words[i - 1] : ""
            if Self.search.contains(word) && !Self.articles.contains(before) || (word == "up" && before == "look") {
                searches = true
                query = Array(words[(i + 1)...].drop { $0 == "for" })
            } else if Self.write.contains(word) && !Self.articles.contains(before) {
                writes = true
                if let end = query.firstIndex(of: word) { query = Array(query[..<end]) }
            }
        }
    }

    static func words(_ s: String) -> [String] {
        s.lowercased().unicodeScalars.split { !$0.isAlphanumeric }.map { String($0) }
    }

    /// Whether `text` is what the user wants to search for.
    func isQuery(_ text: String) -> Bool {
        let words = Self.words(text)
        guard searches, !words.isEmpty, words.count <= query.count else { return false }
        return (0...(query.count - words.count)).contains { Array(query[$0..<($0 + words.count)]) == words }
    }

    var onlySearches: Bool { searches && !writes }
}

/// What the steps before this one put the cursor in.
enum Aim: Equatable, Sendable {
    case field(UiNode)
    /// A button or another control, such as the magnifier that opens a search field.
    case control(UiNode)
    /// A point where the snapshot shows no control, such as a canvas.
    case point
    /// A shortcut such as Command-L or Command-F.
    case searchShortcut

    /// `nil` when the step says nothing about where the cursor is. `.some(nil)` when it is somewhere unknown now.
    static func after(_ tool: String, _ args: JSONValue, _ node: UiNode?) -> Aim?? {
        switch tool {
        case "click", "type_text", "click_number", "select":
            if let node { return isTextField(node) ? .field(node) : .control(node) }
            return tool == "click" ? .point : nil
        case "hotkey", "press", "press_key", "keypress", "key":
            let keys = extractHotkeyString(args).asciiLowercased().replacingText(" ", with: "")
                .replacingText("ctrl", with: "cmd").replacingText("command", with: "cmd")
            if ["cmd+l", "cmd+f", "cmd+k", "cmd+t", "cmd+shift+f", "cmd+space", "/"].contains(keys) { return .searchShortcut }
            return ["tab", "shift+tab", "escape", "esc"].contains(keys) ? .some(nil) : nil
        case "escape", "open_app", "open_url", "open_path", "switch_tab", "window_control", "focus_window": return .some(nil)
        default: return nil
        }
    }
}

/// The rule for one step that sends keys. It is asked again with the live focus at the moment of typing.
struct TypingDestination: Sendable {
    enum Kind: Sendable { case text(String), paste, submit }

    var kind: Kind
    var intent: TypingIntent
    /// The control that the step names.
    var named: UiNode?
    var aim: Aim?
    /// Selected by the user with Eva Lens.
    var pinned: [UiNode] = []
    /// The field with the focus in the last snapshot.
    var seenFocus: UiNode?
    var hasFields: Bool
    var isCanvas: Bool

    /// `nil` for a step that types nothing.
    init?(_ tool: String, _ args: JSONValue, on snap: UiSnapshot?, goal: String, aim: Aim?, pinned: [UiNode]) {
        switch tool {
        case "type_text":
            kind = .text(args["text"]?.stringValue ?? "")
            named = snap?.findNode(id: args["id"]?.stringValue, name: args["name"]?.stringValue)
        case "clipboard_write", "clipboard_copy_files":
            guard args["paste"]?.boolValue == true else { return nil }
            kind = .paste
        case "hotkey", "press", "press_key", "keypress", "key", "hold_key":
            let keys = keyNames(extractHotkeyString(args))
            if keys.contains("v") && (keys.contains("cmd") || keys.contains("ctrl")) {
                kind = .paste
            } else if keys.contains("enter") {
                kind = .submit
            } else {
                return nil
            }
        default: return nil
        }
        intent = TypingIntent(goal)
        self.aim = aim
        self.pinned = pinned
        seenFocus = snap?.nodes.first { $0.hasFocus && isTextField($0) }
        hasFields = snap?.nodes.contains(where: isTextField) ?? false
        isCanvas = snap.map(isCanvasAppSnap) ?? false
    }

    private func label(_ field: UiNode) -> String {
        let kind = switch fieldKind(field) {
        case .search: "search field"
        case .message: "message field"
        case .other: "field"
        }
        return field.name.trimmed().isEmpty ? "an unnamed \(kind)" : "the \(kind) \"\(truncateStr(field.name, 40))\""
    }

    private var verb: String { if case .submit = kind { "submitted" } else { "typed" } }

    /// Why the keys may not be sent, or `nil`. `live` is the control that has the keyboard now, `nil` when macOS does
    /// not tell.
    func refusal(live: UiNode?) -> String? {
        let focus = live.flatMap { isTextField($0) ? $0 : nil }
        if let named, isTextField(named) {
            if let focus, !isSameField(focus, named) {
                return "Nothing was \(verb): the keyboard is in \(label(focus)), not in \(label(named)). Click the right field first."
            }
            return judge(named, isIdentified: true)
        }
        if let focus {
            if case .field(let field)? = aim, isSameField(focus, field) { return judge(focus, isIdentified: true) }
            return judge(focus, isIdentified: false)
        }
        if case .field(let field)? = aim { return judge(field, isIdentified: true) }
        // After a click on something else, the focus in an older snapshot says little.
        if aim == nil, let seenFocus { return judge(seenFocus, isIdentified: false) }
        if case .submit = kind { return nil }
        // Calculator, Terminal, a game or a canvas take keys without a field.
        if named != nil || isCanvas || !hasFields || aim == .point || aim == .searchShortcut { return nil }
        if case .control(let control)? = aim, intent.searches, fieldKind(control) == .search { return nil }
        if intent.writes { return nil }
        return "Nothing was typed: no text field is known to have the keyboard. Pass the id of the right field."
    }

    private func judge(_ field: UiNode, isIdentified: Bool) -> String? {
        if pinned.contains(where: { isSameField($0, field) }) { return nil }
        var isQuery = false
        if case .text(let text) = kind { isQuery = intent.isQuery(text) }
        let isForSearch = intent.onlySearches || isQuery
        let isWrong = switch fieldKind(field) {
        case .search: false
        case .message: isForSearch || !(isIdentified || intent.writes)
        case .other: isForSearch && !isIdentified
        }
        if !isWrong { return nil }
        return isForSearch
            ? "Nothing was \(verb): the user asked to search, and this would go into \(label(field)). Find the search field or address bar and use its id."
            : "Nothing was \(verb): this would go into \(label(field)), which nobody asked to write in. Pass the id of the right field."
    }
}

/// The same field in two readings of the screen.
func isSameField(_ a: UiNode, _ b: UiNode) -> Bool {
    if !a.rect.isEmpty && !b.rect.isEmpty {
        return a.rect.containsPoint(b.center.x, b.center.y) || b.rect.containsPoint(a.center.x, a.center.y)
    }
    return a.role == b.role && a.name == b.name
}
