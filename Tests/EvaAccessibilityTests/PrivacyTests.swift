import EvaCore
import Testing
@testable import EvaAccessibility

@Suite struct PrivacyTests {
    private let apps = ["1password", "keepass"]
    private func window(_ hwnd: Int, _ title: String, _ app: String, _ rect: Rect = Rect()) -> WindowInfo {
        WindowInfo(hwnd: hwnd, title: title, processName: app, rect: rect)
    }

    @Test func anExcludedWindowKeepsOnlyItsNumberAndPosition() {
        let rect = Rect(left: 0, top: 0, right: 800, bottom: 600)
        let snap = UiSnapshot(
            window: window(4, "Personal Vault", "1Password", rect), openWindows: [window(4, "Personal Vault", "1Password")],
            browserTabs: [BrowserTab(title: "Vault tab")], nodes: [UiNode(id: "e1", role: "text", name: "hunter2")])
        let hidden = snap.withholding(apps)
        #expect(hidden.isExcludedWindow && hidden.nodes.isEmpty && hidden.openWindows.isEmpty && hidden.browserTabs.isEmpty)
        #expect(hidden.window == WindowInfo(hwnd: 4, rect: rect))
        // A second pass, when the window can no longer be recognised by name, changes nothing.
        #expect(hidden.withholding(apps) == hidden)
        let prompt = hidden.toCompactPrompt(maxNodes: 90)
        #expect(prompt.containsText(excludedWindowNotice))
        for secret in ["Vault", "1Password", "hunter2"] { #expect(!prompt.containsText(secret), "\(secret)") }
    }

    @Test func otherWindowsOnlyLoseTheExcludedEntries() {
        let snap = UiSnapshot(
            window: window(1, "Inbox", "Mail"),
            openWindows: [window(1, "Inbox", "Mail"), window(4, "Personal Vault", "1Password")],
            browserTabs: [BrowserTab(title: "News"), BrowserTab(title: "1Password: Logins")],
            nodes: [UiNode(id: "e1", role: "btn", name: "Reply")])
        let seen = snap.withholding(apps)
        #expect(!seen.isExcludedWindow && seen.nodes == snap.nodes && seen.window == snap.window)
        #expect(seen.openWindows.map(\.title) == ["Inbox"])
        #expect(seen.browserTabs.map(\.title) == ["News"])
        #expect(snap.withholding([]) == snap)
    }

    @Test func aPictureIsRefusedOnlyWhereAnExcludedWindowShows() {
        let front = ShownWindow(window(1, "Inbox", "Mail", Rect(left: 0, top: 0, right: 500, bottom: 500)))
        let vault = ShownWindow(window(4, "Vault", "KeePassXC", Rect(left: 400, top: 0, right: 900, bottom: 500)))
        let area = front.info.rect
        // Behind the front window, but its other half is still on the screen.
        #expect(!showsExcludedApp(area, [front, vault], apps))
        #expect(showsExcludedApp(nil, [front, vault], apps))
        #expect(showsExcludedApp(Rect(left: 450, top: 0, right: 600, bottom: 100), [front, vault], apps))
        // In front, or behind something that may be see-through.
        #expect(showsExcludedApp(area, [vault, front], apps))
        #expect(showsExcludedApp(area, [ShownWindow(front.info, isOpaque: false), vault], apps))
        #expect(!showsExcludedApp(nil, [front, vault], []))
        #expect(shownWindow(at: 450, 10, [front, vault])?.hwnd == 1)
        #expect(shownWindow(at: 700, 10, [front, vault])?.hwnd == 4)
    }
}

/// An accessibility tree in memory.
private final class Element: NamedElement {
    var attributes: [String: String], links: [String: Element], items: [Element]

    init(_ attributes: [String: String] = [:], links: [String: Element] = [:], _ items: [Element] = []) {
        (self.attributes, self.links, self.items) = (attributes, links, items)
    }

    func text(_ attribute: String) -> String? { attributes[attribute] }
    func element(_ attribute: String) -> Element? { links[attribute] }
    func children(max: Int) -> [Element] { Array(items.prefix(max)) }
}

@Suite struct NamingTests {
    private func name(_ el: Element, _ role: String, value: String? = nil) -> String {
        controlName(
            el, role: role, title: el.text("AXTitle") ?? "", description: el.text("AXDescription") ?? "", value: value)
    }

    @Test func aControlIsNamedByItsOwnLabelThenByItsChildren() {
        let text = Element(["AXRole": "AXStaticText", "AXValue": "Delete account"])
        let button = Element([:], [Element(["AXRole": "AXGroup"], [text])])
        #expect(name(button, "btn") == "Delete account")
        button.attributes["AXDescription"] = "Remove"
        #expect(name(button, "btn") == "Remove")
        button.attributes["AXTitle"] = "Close"
        #expect(name(button, "btn") == "Close")

        #expect(name(Element([:], [Element(["AXRole": "AXImage", "AXDescription": "Trash"])]), "link") == "Trash")
        #expect(name(Element(["AXPlaceholderValue": "Password"]), "edit") == "Password")
        let label = Element(["AXValue": "Email"])
        #expect(name(Element(links: ["AXTitleUIElement": label]), "combo") == "Email")
        #expect(name(Element(), "text", value: "12:30") == "12:30")
        #expect(name(Element([:], [text]), "group") == "")
    }

    /// The name from the snapshot and the name right before the click come from the same function, so a button that
    /// only its text labels is still the same button.
    @Test func aButtonNamedByItsTextPassesTheCheckUntilTheTextChanges() {
        let rect = Rect(left: 0, top: 0, right: 80, bottom: 20)
        let text = Element(["AXRole": "AXStaticText", "AXValue": "Next"]), button = Element([:], [text])
        let seen = name(button, "btn")
        func check() -> TargetVerification {
            verifyLiveTarget(
                expectedRole: "btn", expectedName: seen, expectedRect: rect, liveRole: "btn", liveName: name(button, "btn"),
                liveRect: rect, liveEnabled: true, liveOffscreen: false, isProtected: false)
        }
        #expect(check() == .matched(center: (40, 10)))
        text.attributes["AXValue"] = "Delete"
        #expect(check() == .staleTarget(reason: "target label changed from 'Next' to 'Delete' (destructive label!)"))
    }
}
