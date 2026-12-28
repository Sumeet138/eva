// Deterministic shortcuts only for complete, unambiguous requests or clear
// multi-clause prefixes ("open docs and type ...", "open blender, delete cube").
// Also resolves installed apps via `AppCatalog` so ANY installed app
// launches in <25ms mid-sentence while the user is still speaking!

import EvaAccessibility
import EvaCore
import EvaDesktop
import EvaProviders

struct LocalLaunch: Equatable, Sendable {
    var tool: String
    var args: JSONValue
    /// True when the user's goal has more instructions after the launch (or is still streaming),
    /// so the harness must continue into the LLM loop after launching instead of calling Done.
    var hasTrailingClause: Bool
}

enum Local {
    typealias Action = (tool: String, args: JSONValue)

    static let back = "cmd+["
    static let forward = "cmd+]"
    static let redo = "cmd+shift+z"

    static func key(_ letter: String) -> String { "cmd+\(letter)" }

    private static func hotkey(_ keys: String) -> Action { ("hotkey", ["keys": .string(keys)]) }
    private static func openUrl(_ url: String) -> Action { ("open_url", ["url": .string(url)]) }
    private static func openApp(_ app: String) -> Action { ("open_app", ["app": .string(app)]) }
    private static let focusBrowser: Action = ("window_control", ["action": "focus", "title": "browser"])

    /// The rest of `text` after the first of `prefixes` that matches.
    private static func after(_ text: some StringProtocol, _ prefixes: [String]) -> Substring? {
        let text = String(text)[...]
        return prefixes.lazy.compactMap { text.strippingPrefix($0) }.first
    }

    private static func trimSentenceEnd(_ s: some StringProtocol) -> String {
        String(String(s).trimmed().trimmingScalarsEnd { [".", "!", "?"].contains($0) })
    }

    // MARK: Normalizing speech

    private static let hesitations = [
        "? uh, ", "? uh ", "? um, ", "? um ", ", uh, ", ", um, ", " uh, ", " um, ", " uh ", " um ",
    ]
    private static let leads = [
        "uh", "um", "erm", "oh", "hey", "yo", "bro", "okay", "ok", "alright", "cool", "nice", "yeah", "yes", "so",
        "but", "and", "now", "actually", "wait no", "wait", "how can you", "again you", "can you", "could you",
        "would you", "please", "just",
    ]

    private static func command(_ goal: String) -> String {
        if let english = Russian.command(goal) { return english }
        // Normalize Cohere/ASR mid-pause punctuation & hesitations like
        // "open? uh, tic-tac-toe" or "can you? okay, can you? open docs"
        let normalized = hesitations.reduce(trimSentenceEnd(goal).asciiLowercased()) {
            $0.replacingText($1, with: " ")
        }
        let gaps: [Unicode.Scalar] = [" ", ",", "?", ".", "!"]
        var rest = normalized.trimmed()[...]
        while true {
            let before = rest
            for lead in leads {
                if let after = rest.strippingPrefix(lead), let next = after.unicodeScalars.first, gaps.contains(next) {
                    rest = after.trimmingScalarsStart { gaps.contains($0) }
                }
            }
            if rest == before { break }
        }
        // Collapse any lingering pause punctuation right after the launch verb (e.g. "open? docs")
        return rest.replacingText("open? ", with: "open ")
            .replacingText("open, ", with: "open ")
            .replacingText("launch? ", with: "launch ")
            .replacingText("play? ", with: "play ")
    }

    // MARK: Known destinations

    private static let sites: [String: String] = table([
        (["youtube", "you tube", "yt"], "https://www.youtube.com/"),
        (["google docs", "docs", "google doc"], "https://docs.google.com/"),
        (["google sheets", "sheets"], "https://sheets.google.com/"),
        (["google slides", "slides"], "https://slides.google.com/"),
        (["gmail", "google mail"], "https://mail.google.com/"),
        (["whatsapp", "whats app"], "https://web.whatsapp.com/"),
        (["x", "twitter"], "https://x.com/"),
        (["chatgpt", "chat gpt"], "https://chatgpt.com/"),
        (["claude"], "https://claude.ai/"),
        (["gemini"], "https://gemini.google.com/"),
        (["github", "git hub"], "https://github.com/"),
        (["google"], "https://www.google.com/"),
        (["excalidraw", "xcalidraw", "xkly draw", "x carry draw", "x-carry draw", "excaliber draw", "excalibur draw"],
         "https://excalidraw.com/"),
        (["figma"], "https://www.figma.com/"),
        (["krea", "krea ai"], "https://www.krea.ai/"),
        (["reddit"], "https://www.reddit.com/"),
        (["linkedin", "linked in"], "https://www.linkedin.com/"),
        (["notion"], "https://www.notion.so/"),
        (["vercel"], "https://vercel.com/"),
        (["perplexity"], "https://www.perplexity.ai/"),
        (["netflix"], "https://www.netflix.com/"),
        (["twitch"], "https://www.twitch.tv/"),
        (["instagram"], "https://www.instagram.com/"),
        (["amazon"], "https://www.amazon.com/"),
        (["wikipedia"], "https://www.wikipedia.org/"),
        (["google drive", "drive"], "https://drive.google.com/"),
        (["google calendar", "calendar"], "https://calendar.google.com/"),
        (["google maps", "maps"], "https://maps.google.com/"),
        (["chess", "chess.com", "chess dot com"], "https://www.chess.com/"),
        (["tic tac toe", "tic-tac-toe", "tictactoe"], "https://www.google.com/search?q=tic+tac+toe"),
        (["krillion", "krillian", "krilion", "krilian", "grillian", "guralian", "crillion", "krillion game"],
         "https://krillion.io/"),
    ])

    private static let desktopApps: [String: String] = table([
        (["file explorer", "my file explorer", "explorer", "files"], "explorer"),
        (["calculator", "calc"], "calculator"),
        (["notepad"], "notepad"),
        (["spotify"], "spotify"),
        (["discord"], "discord"),
        (["settings"], "settings"),
        (["paint", "ms paint", "microsoft paint"], "paint"),
        (["blender"], "blender"),
        (["audacity"], "audacity"),
        (["capcut"], "capcut"),
        (["terminal"], "terminal"),
        (["powershell"], "powershell"),
        (["dia", "dia browser"], "Dia"),
    ])

    /// What "open <name>" does when it differs from the lists above: "open docs" makes a new document.
    private static let launches: [String: Action] = {
        var out: [String: Action] = [:]
        func add(_ names: [String], _ action: Action) { for n in names { out[n] = action } }
        add(["google docs", "docs", "google doc", "a google doc", "new doc", "new google doc", "a new doc",
             "a new google doc", "blank doc", "blank google doc"], openUrl("https://docs.new"))
        add(["google sheets", "sheets", "new sheet", "a new sheet"], openUrl("https://sheets.new"))
        add(["google slides", "slides", "new slide", "a new slide"], openUrl("https://slides.new"))
        add(["browser", "my browser", "the browser", "web browser"], focusBrowser)
        for (names, folder) in [
            (["downloads", "my downloads", "downloads folder", "file explorer downloads"], "Downloads"),
            (["desktop", "my desktop", "desktop folder"], "Desktop"),
            (["documents", "my documents", "documents folder"], "Documents"),
            (["pictures", "my pictures", "pictures folder"], "Pictures"),
            (["videos", "my videos", "videos folder"], "Videos"),
            (["music", "my music", "music folder"], "Music"),
        ] { add(names, ("open_path", ["path": .string(folder)])) }
        add(["calc"], openApp("calc"))
        return out
    }()

    private static func table(_ rows: [([String], String)]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: rows.flatMap { names, value in names.map { ($0, value) } })
    }

    /// The installed app called exactly `name`, or `name` followed by a space or a dash.
    private static func catalogApp(_ name: String, _ apps: AppCatalog?) -> String? {
        guard let best = apps?.search(name, 1).first?.name else { return nil }
        guard let rest = best.asciiLowercased().strippingPrefix(name) else { return nil }
        return rest.isEmpty || rest.startsWith(" ") || rest.startsWith("-") ? best : nil
    }

    /// The installed app to open in place of the site `name`, when the user prefers the app.
    /// Every spoken form of the site counts: "whats app" finds WhatsApp.
    private static func desktopApp(forSite name: String, _ apps: AppCatalog?) -> String? {
        guard let apps, let url = sites[name] else { return nil }
        let forms = sites.filter { $0.value == url }.keys.sorted()
        guard forms.contains(where: apps.launchPreference.wantsApp) else { return nil }
        // "x" and "yt" are too short to be an app's name.
        return forms.lazy.filter { $0.utf8.count >= 4 }.compactMap { apps.exact($0)?.name }.first
    }

    // MARK: Launching

    static func launch(_ goal: String) -> Action? { launch(goal, isFinal: true, nil) }

    /// Instant target-return / tab-switch resolver for `"go back to whatsapp"`, `"return to youtube"`,
    /// `"switch back to paint"`, `"switch to github"`, etc. NEVER fires browser Back
    /// when a destination target is named; switches to the already-open tab or window instead!
    private static func switchTarget(_ cmd: String, isFinal: Bool, _ apps: AppCatalog?) -> Action? {
        guard let raw = after(cmd, [
            "go back to ", "back to ", "return to ", "switch back to ", "switch to ", "bring back ",
            "take me back to ", "jump back to ", "hop back to ", "go back on ", "back on ",
        ])?.trimmed() else { return nil }

        if raw.isEmpty || [" and ", " then ", ", "].contains(where: { raw.containsText($0) })
            || [" and", " then", ","].contains(where: { raw.endsWith($0) }) { return nil }

        // "go back to the previous page" / "go back to last page" IS browser history Back!
        if ["previous page", "the previous page", "last page", "the last page", "previous", "before"].contains(raw) {
            return isFinal ? hotkey(back) : nil
        }

        var target = raw
        for suffix in [
            " on my browser", " in my browser", " on browser", " in browser", " on the browser", " in the browser",
            " tab", " window", " page", " app", " please",
        ] {
            if let rest = target.strippingSuffix(suffix) { target = rest.trimmed() }
        }
        if ["browser", "my browser", "the browser", "web browser"].contains(target) { return focusBrowser }
        for lead in ["the ", "my "] {
            if let rest = target.strippingPrefix(lead) { target = rest.trimmed() }
        }

        // Skip generic pronouns, STT mishearings like "our screen", and self ("Eva")
        if target.utf8.count < 2 || isSelfTargetQuery(target) || [
            "it", "that", "this", "there", "here", "where", "screen", "our screen", "my screen", "home", "top",
            "bottom", "our", "a", "an",
        ].contains(target) { return nil }

        let site = sites[target]
        var app = desktopApps[target]
        if site == nil && app == nil && target.utf8.count >= 4 { app = catalogApp(target, apps) }

        // Mid-sentence partial speech safety: only fire early when the target is an unambiguous known
        // site or app (never on partial fragments like "Now go back to our"!).
        if !isFinal && site == nil && app == nil { return nil }

        var payload: [String: JSONValue] = ["target": .string(target)]
        if let site { payload["fallback_url"] = .string(site) }
        if let app { payload["fallback_app"] = .string(app) }
        return ("switch_tab", .object(payload))
    }

    static func launch(_ goal: String, isFinal: Bool, _ apps: AppCatalog?) -> Action? {
        // Preserve exact case for direct URLs (e.g. file:///C:/Users/... or https://...)
        let trimmed = trimSentenceEnd(goal)
        let low = trimmed.asciiLowercased()
        for prefix in ["open ", "go to ", "launch ", "start "] where low.startsWith(prefix) {
            let target = String(trimmed.utf8.dropFirst(prefix.utf8.count))!.trimmed()
            if target.containsText("://") && !hasWhitespace(target) { return openUrl(target) }
        }

        let cmd = command(goal)
        if let action = switchTarget(cmd, isFinal: isFinal, apps) { return action }
        // CRITICAL: instant browser nav hotkeys ("go back" -> Back, "close tab" -> cmd+w)
        // MUST ONLY fire on a finalized utterance! On a live partial ("Now go back."), the user may
        // still be saying "...to WhatsApp", so firing Back mid-sentence breaks the current tab!
        if let action = instantScroll(cmd) ?? (isFinal ? instantNavHotkey(cmd) : nil) { return action }
        // Finalized bare well-known site/app utterance (e.g. user says "LinkedIn." or "Excalidraw."
        // as a quick follow-up correction): execute locally in <50ms instead of a 10s LLM turn!
        if isFinal && cmd.splitWhitespace().count <= 2 {
            if cmd != "x" && cmd != "google", let url = sites[cmd] {
                if let app = desktopApp(forSite: cmd, apps) { return openApp(app) }
                return ("switch_tab", ["target": .string(cmd), "fallback_url": .string(url)])
            }
            if let app = desktopApps[cmd] { return openApp(app) }
        }

        guard let rest = after(cmd, ["open ", "go to ", "launch ", "start "])?.trimmed() else { return nil }
        var name = (after(rest, ["a ", "an ", "the "]) ?? rest[...]).trimmed()
        var explicitBrowser = false
        for suffix in [
            " on my browser", " in my browser", " on browser", " in browser", " on the browser", " in the browser",
            " in this", " here",
        ] {
            if let head = name.strippingSuffix(suffix) {
                name = head.trimmed()
                explicitBrowser = suffix.containsText("browser")
                break
            }
        }

        if let action = launches[name] { return action }
        // Single-letter "x" on partial speech is frequently the prefix of "xcalidraw" (Excalidraw):
        // only fast-launch x.com on finalized speech (or explicit "twitter")!
        if name != "yt" && name != "git hub" && (name != "x" || isFinal), let url = sites[name] {
            if !explicitBrowser, let app = desktopApp(forSite: name, apps) { return openApp(app) }
            return openUrl(url)
        }
        if let app = desktopApps[name] { return openApp(app) }

        // Direct bare domain like "excalidraw.com", "krea.ai", "rust-lang.org"
        let domains = [".com", ".ai", ".io", ".org", ".dev", ".app", ".net", ".co", ".gg", ".tv", ".so"]
        if !hasWhitespace(name), domains.contains(where: { name.endsWith($0) && name.utf8.count > $0.utf8.count + 1 }) {
            return openUrl("https://\(name)")
        }
        // Explicit "open <X> on my browser" -> instant Google search with 0 LLM turns!
        if explicitBrowser && name.utf8.count >= 2 && !name.startsWith("my ") {
            return openUrl("https://www.google.com/search?q=\(encodeQueryParam(name))")
        }
        // Dynamically match any installed app in AppCatalog (exact or clean prefix match, >= 4 chars)
        if name.utf8.count >= 4 && !isSelfTargetQuery(name) && !name.containsText(".")
            && !name.startsWith("my ") && !name.startsWith("the ") {
            return catalogApp(name, apps).map(openApp)
        }
        return nil
    }

    private static func hasWhitespace(_ s: String) -> Bool { s.unicodeScalars.contains { $0.properties.isWhitespace } }

    /// Instant <20ms local fast-path for unambiguous scroll voice/text commands.
    private static func instantScroll(_ cmd: String) -> Action? {
        let normalized = (cmd.strippingPrefix("keep ") ?? cmd[...]).trimmed()
        switch normalized {
        case "page down", "go down a page": return hotkey("pagedown")
        case "page up", "go up a page": return hotkey("pageup")
        case "go to top", "go to the top", "scroll to top", "scroll to the top": return hotkey("home")
        case "go to bottom", "go to the bottom", "scroll to bottom", "scroll to the bottom": return hotkey("end")
        default: break
        }
        guard let rest = normalized.strippingPrefix("scroll ")?.trimmed() else { return nil }
        let direction: String, amount: Int64
        switch rest {
        case "down", "down more", "more down", "further down", "more": (direction, amount) = ("down", 7)
        case "down a bit", "down a little", "down slightly", "slightly down", "a bit down", "a little down":
            (direction, amount) = ("down", 4)
        case "down a lot", "way down", "all the way down", "to bottom", "to the bottom":
            (direction, amount) = ("down", 12)
        case "up", "back up", "up more", "more up", "further up": (direction, amount) = ("up", 7)
        case "up a bit", "up a little", "up slightly", "slightly up", "a bit up", "a little up", "back up a bit",
             "back up a little": (direction, amount) = ("up", 4)
        case "up a lot", "way up", "all the way up", "back up a lot", "to top", "to the top":
            (direction, amount) = ("up", 12)
        case "left", "more left", "left more": (direction, amount) = ("left", 6)
        case "right", "more right", "right more": (direction, amount) = ("right", 6)
        default: return nil
        }
        return ("scroll", ["direction": .string(direction), "amount": .int(amount)])
    }

    /// Instant <20ms local fast-path for standard browser/desktop navigation, editing, zoom,
    /// window, and volume/media hotkeys.
    private static func instantNavHotkey(_ cmd: String) -> Action? {
        switch cmd {
        case "go back", "navigate back": return hotkey(back)
        case "go forward", "navigate forward": return hotkey(forward)
        case "refresh", "reload", "refresh page", "reload page", "refresh this page", "reload this page":
            return hotkey(key("r"))
        case "close tab", "close this tab": return hotkey(key("w"))
        case "new tab", "open new tab", "open a new tab": return hotkey(key("t"))
        case "next tab", "switch to next tab": return hotkey("ctrl+tab")
        case "previous tab", "prev tab", "last tab", "switch to previous tab": return hotkey("ctrl+shift+tab")
        case "reopen tab", "reopen closed tab", "reopen last tab": return hotkey(key("shift+t"))
        case "undo", "undo that", "undo last", "undo it": return hotkey(key("z"))
        case "redo", "redo that", "redo it": return hotkey(redo)
        case "copy", "copy that", "copy this", "copy it": return hotkey(key("c"))
        case "paste", "paste it", "paste that", "paste here": return hotkey(key("v"))
        case "cut", "cut that", "cut this": return hotkey(key("x"))
        case "select all", "select everything": return hotkey(key("a"))
        case "save", "save this", "save file", "save it": return hotkey(key("s"))
        case "zoom in", "zoom in a bit": return hotkey(key("+"))
        case "zoom out", "zoom out a bit": return hotkey(key("-"))
        case "reset zoom", "actual size": return hotkey(key("0"))
        case "find on page", "open find": return hotkey(key("f"))
        case "press enter", "hit enter": return hotkey("enter")
        case "press escape", "hit escape", "deselect": return hotkey("escape")
        case "volume up", "turn up the volume", "turn volume up", "louder": return hotkey("volume_up")
        case "volume down", "turn down the volume", "turn volume down", "quieter": return hotkey("volume_down")
        case "next song", "next track", "skip song", "skip track": return hotkey("media_next")
        case "previous song", "previous track", "last song": return hotkey("media_prev")
        case "minimize", "minimize window", "minimize this", "minimize this window":
            return ("window_control", ["action": "minimize", "title": ""])
        case "maximize", "maximize window", "maximize this", "maximize this window":
            return ("window_control", ["action": "maximize", "title": ""])
        default: return nil
        }
    }

    /// Instant YouTube deep-search launcher: turns `"open skydive's launch video on youtube"`,
    /// `"play lofi beats on youtube"`, `"put a youtube video about rust"`, or `"search youtube for X"`
    /// directly into `open_url("https://www.youtube.com/results?search_query=...")` with zero wasted
    /// screenshot/list_apps turns. When the user asked to open/play/watch/put a video, sets
    /// `hasTrailingClause = true` so the LLM immediately clicks the matching `/watch?v=` result.
    private static func youtubeSearchLaunch(_ goal: String, isFinal: Bool) -> LocalLaunch? {
        let cmd = command(goal)
        let query: Substring
        var opensVideo = true
        if let q = after(cmd, ["search youtube for ", "search on youtube for ", "search youtube "]) {
            if !isFinal { return nil }
            query = q
            opensVideo = false
        } else if let head = cmd.strippingSuffix(" on youtube") ?? cmd.strippingSuffix(" in youtube") {
            guard let q = after(head, [
                "open ", "play ", "watch ", "put on ", "put ", "find ", "look up ", "pull up ",
            ]) else { return nil }
            query = q
        } else if isFinal {
            guard let rest = after(cmd, ["open ", "play ", "watch ", "put on ", "put "]),
                  let video = after(rest, ["a youtube video ", "youtube video ", "a yt video ", "yt video "])
            else { return nil }
            query = after(video, ["of ", "about ", "on ", "for "]) ?? video
        } else {
            return nil
        }

        var clean = query.trimmed()[...]
        for article in ["a ", "the "] {
            while let rest = clean.strippingPrefix(article) { clean = rest }
        }
        let text = clean.trimmed()
        if text.utf8.count < 2 || ["video", "videos", "music", "something", "this", "that", "it"].contains(text) {
            return nil
        }
        let action = openUrl("https://www.youtube.com/results?search_query=\(encodeQueryParam(text))")
        return LocalLaunch(tool: action.tool, args: action.args, hasTrailingClause: opensVideo || !isFinal)
    }

    /// Instant mid-sentence launcher for action-in-app phrases like `"make it in blender"`,
    /// `"play krillion for me"`, or `"play chess against the bot"` so the target app/game opens
    /// immediately (<25ms) while the LLM plans the task!
    private static func actionInTargetLaunch(_ goal: String) -> LocalLaunch? {
        let cmd = command(goal)
        if cmd.endsWith(" in blender") || (cmd.startsWith("make a ") && cmd.containsText(" in blender")) {
            return LocalLaunch(tool: "open_app", args: ["app": "blender"], hasTrailingClause: true)
        }
        if ["play krillion", "play krillian", "play krilion", "play krilian", "play grillian"]
            .contains(where: { cmd == $0 || cmd.startsWith("\($0) ") }) {
            return LocalLaunch(
                tool: "switch_tab", args: ["target": "krillion", "fallback_url": "https://krillion.io/"],
                hasTrailingClause: true)
        }
        if cmd.startsWith("play chess") || (cmd.containsText("chess.com") && cmd.containsText("checkmate")) {
            return LocalLaunch(
                tool: "switch_tab", args: ["target": "chess", "fallback_url": "https://www.chess.com/play/computer"],
                hasTrailingClause: true)
        }
        if ["play tic tac toe", "play tic-tac-toe", "play tictactoe"].contains(where: { cmd.startsWith($0) }) {
            return LocalLaunch(
                tool: "open_url", args: ["url": "https://www.google.com/search?q=tic+tac+toe"], hasTrailingClause: true)
        }
        return nil
    }

    private static func encodeQueryParam(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            switch b {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."),
                 UInt8(ascii: "~"):
                out.unicodeScalars.append(Unicode.Scalar(b))
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                if !out.isEmpty && !out.endsWith("+") { out += "+" }
            default:
                let hex = String(b, radix: 16, uppercase: true)
                out += hex.utf8.count == 1 ? "%0\(hex)" : "%\(hex)"
            }
        }
        return String(out.trimmingScalarsEnd { $0 == "+" })
    }

    /// Instant <15ms fast-path for `"open (my) file explorer and go to downloads/desktop/documents"`
    /// and `"search <query> on google"` / `"google <query>"` (when final).
    private static func directFolderOrWebSearch(_ goal: String, isFinal: Bool) -> LocalLaunch? {
        let cmd = command(goal)
        for (needle, folder) in [
            ("go to downloads", "Downloads"), ("to downloads", "Downloads"), ("go to desktop", "Desktop"),
            ("go to documents", "Documents"), ("go to pictures", "Pictures"), ("go to videos", "Videos"),
        ] where cmd.containsText("explorer") && cmd.endsWith(needle) {
            return LocalLaunch(tool: "open_path", args: ["path": .string(folder)], hasTrailingClause: !isFinal)
        }
        guard isFinal else { return nil }
        let query = after(cmd, ["google ", "search google for ", "search on google for "])
            ?? cmd.strippingSuffix(" on google").flatMap { after($0, ["search ", "search for ", "look up "]) }
        guard let q = query?.trimmed(), q.utf8.count >= 2 else { return nil }
        let action = openUrl("https://www.google.com/search?q=\(encodeQueryParam(q))")
        return LocalLaunch(tool: action.tool, args: action.args, hasTrailingClause: false)
    }

    /// Dispatches unambiguous launches immediately, including mid-sentence prefixes like
    /// "open google docs and", "open calculator and", or "open blender, delete the cube"
    /// so the browser or desktop app opens in <25ms WHILE the user keeps speaking!
    static func earlyLaunch(_ input: SteerEvent, _ apps: AppCatalog?) -> LocalLaunch? {
        if let special = directFolderOrWebSearch(input.text, isFinal: input.isFinal) { return special }
        if let (tool, args) = launch(input.text, isFinal: input.isFinal, apps) {
            return LocalLaunch(tool: tool, args: args, hasTrailingClause: !input.isFinal)
        }
        if let youtube = youtubeSearchLaunch(input.text, isFinal: input.isFinal) { return youtube }
        if let action = actionInTargetLaunch(input.text) { return action }

        let raw = trimSentenceEnd(input.text)
        let low = raw.asciiLowercased()
        /// The first `count` bytes of the original text, which has the same layout as `low`.
        func head(_ count: Int) -> String {
            String(raw[..<raw.utf8.index(raw.startIndex, offsetBy: count)].trimmingScalarsEnd { $0 == "," })
        }

        // 1. Trailing conjunction (works even on a paused partial like "Open Calculator and")
        for suffix in [" and", " then", " а потом", " и потом", " и", " потом", " затем", ","] {
            if let before = low.strippingSuffix(suffix),
               let (tool, args) = launch(head(before.utf8.count), isFinal: false, apps) {
                return LocalLaunch(tool: tool, args: args, hasTrailingClause: true)
            }
        }
        // 2. Multi-clause sentence: "open google docs and type what's up" / "go back to whatsapp and message saim"
        for separator in [" and ", " then ", " а потом ", " и потом ", " и ", " потом ", " затем ", ", "] {
            if let (before, tail) = low.splitOnce(separator), !tail.trimmed().isEmpty,
               let (tool, args) = launch(head(before.utf8.count), isFinal: input.isFinal, apps) {
                return LocalLaunch(tool: tool, args: args, hasTrailingClause: true)
            }
        }
        return nil
    }

    // MARK: Pointing at the screen

    /// Location questions point to an existing control or text. Preserve filenames and punctuation.
    static func locationQuery(_ goal: String) -> String? {
        guard let found = after(command(goal), [
            "show me where ", "show where ", "where exactly is ", "where is ", "where's ", "where’s ",
            "where can i find ", "where does it say ", "point out ", "point to ", "highlight ", "locate ",
            "find on screen ",
        ]) else { return nil }
        var q = found.trimmed()
        func dropSuffixes(_ suffixes: [String]) {
            for s in suffixes { q = (q.strippingSuffix(s) ?? q[...]).trimmed() }
        }
        dropSuffixes([
            " please", " on my screen", " on the screen", " on this page", " on screen", " written", " located",
            " shown", " is", " appears",
        ])
        for prefix in [
            "is ", "it says ", "it reads ", "i can find ", "the ", "file named ", "file called ", "file ", "words ",
            "word ", "phrase ", "text ",
        ] { q = (q.strippingPrefix(prefix) ?? q[...]).trimmed() }
        dropSuffixes([" file", " button", " link"])
        q = q.trimmingScalars { ["\"", "'", "“", "”", "‘", "’"].contains($0) }.trimmed()
        return q.isEmpty ? nil : q.lowercased()
    }

    /// `q` as whole words.
    private static func containsPhrase(_ text: String, _ q: String) -> Bool {
        func isWord(_ c: Unicode.Scalar?) -> Bool { c.map { $0.isAlphanumeric || $0 == "_" } ?? false }
        var rest = text[...]
        while let (before, after) = rest.splitOnce(q) {
            if !isWord(text[..<before.endIndex].unicodeScalars.last) && !isWord(after.unicodeScalars.first) { return true }
            rest = after
        }
        return false
    }

    static func pointOut(_ goal: String, _ snap: UiSnapshot) -> LocalLaunch? {
        guard let q = locationQuery(goal) else { return nil }
        var best = 0
        var hit: UiNode?
        for node in snap.nodes where !node.rect.isEmpty && !["doc", "window", "pane"].contains(node.role) {
            var score = 0
            for field in [node.name, node.value ?? ""] {
                let text = field.trimmed().lowercased()
                if text == q {
                    score = 2
                    break
                }
                // Never silently select the wrong file by matching a prefix like setup.exe.bak.
                if !q.containsText(".") && q.scalarCount >= 3 && containsPhrase(text, q) { score = 1 }
            }
            if score > best {
                best = score
                hit = node
            } else if score == best, let other = hit, other.rect != node.rect {
                hit = nil
            }
        }
        guard let node = hit else { return nil }
        let label = best == 2 && node.name.equalsIgnoringASCIICase(q) ? node.name : q
        return LocalLaunch(
            tool: "annotate_screen", args: ["id": .string(node.id), "label": .string(label), "arrow": false],
            hasTrailingClause: false)
    }

    /// Zero-LLM local click when a finalized spoken/typed command directly names a unique
    /// visible enabled UIA button (e.g. `"show full message"`, `"click show full message"`).
    static func clickVisibleButton(_ goal: String, _ snap: UiSnapshot) -> LocalLaunch? {
        let cmd = command(goal)
        let raw = (after(cmd, [
            "click on ", "click the ", "click ", "press the ", "press ", "tap the ", "tap ",
        ]) ?? cmd[...]).trimmed()
        let target = (raw.strippingSuffix(" button") ?? raw.strippingSuffix(" btn") ?? raw[...]).trimmed()
        if target.utf8.count < 4 || target.containsText(" and ") || target.containsText(" then ") { return nil }
        let matches = snap.nodes.lazy.filter { n in
            ["btn", "link", "tab"].contains(n.role) && n.isEnabled && !n.isProtected && !n.rect.isEmpty
                && n.name.trimmed().equalsIgnoringASCIICase(target)
        }.prefix(2)
        // Must be unique and non-consequential so Send/Delete/Submit still go through full safety gates
        guard matches.count == 1, let node = matches.first else { return nil }
        let args: JSONValue = ["id": .string(node.id), "name": .string(node.name)]
        if isConsequentialStep("click", args) { return nil }
        return LocalLaunch(tool: "click", args: args, hasTrailingClause: false)
    }

    // MARK: Playback

    static func playback(_ goal: String, _ snap: UiSnapshot) -> Action? {
        let isYoutubeWatch = snap.nodes.contains {
            $0.role == "doc" && $0.value?.startsWith("https://www.youtube.com/watch?") == true
        }
        let title = snap.window.title.asciiLowercased(), process = snap.window.processName.asciiLowercased()
        let isMediaWindow = isYoutubeWatch || [
            "youtube", "spotify", "netflix", "twitch", "vlc", "media player", "prime video", "disney+", "soundcloud",
        ].contains { title.containsText($0) || process.containsText($0) }

        /// Clicks the page's own button when exactly one matches, else sends YouTube's key, else `other`.
        func control(_ names: [String] = [], youtube: String?, other: String?) -> Action? {
            if isYoutubeWatch {
                let matches = snap.nodes.lazy.filter { n in
                    n.role == "btn" && n.isEnabled && names.contains { n.name.equalsIgnoringASCIICase($0) }
                }.prefix(2)
                if matches.count == 1, let button = matches.first { return ("click", ["id": .string(button.id)]) }
                if let youtube { return hotkey(youtube) }
            }
            return other.map(hotkey)
        }
        let media = { (keys: String) in isMediaWindow ? keys : nil }

        switch command(goal) {
        case "pause", "pause it", "pause video", "pause the video", "pause this video", "pause music", "pause the music":
            return control(["Pause (k)", "Pause keyboard shortcut k"], youtube: "k", other: media("media_play_pause"))
        case "play", "play it", "play video", "play the video", "play this video", "resume", "resume video",
             "resume the video", "resume music", "unpause":
            return control(["Play (k)", "Play keyboard shortcut k"], youtube: "k", other: media("media_play_pause"))
        case "mute", "mute it", "mute video", "mute the video":
            return control(["Mute (m)", "Mute keyboard shortcut m"], youtube: "m", other: "volume_mute")
        case "unmute", "unmute it", "unmute video", "unmute the video":
            return control(["Unmute (m)", "Unmute keyboard shortcut m"], youtube: "m", other: "volume_mute")
        case "fullscreen", "full screen", "make it fullscreen", "make it full screen":
            return control(["Full screen (f)", "Full screen keyboard shortcut f"], youtube: nil, other: media("f"))
        case "exit fullscreen", "exit full screen", "leave fullscreen":
            return control(
                ["Exit full screen (f)", "Exit full screen keyboard shortcut f"], youtube: nil, other: media("escape"))
        case "skip forward", "fast forward", "forward 10 seconds", "skip 10 seconds":
            return control(youtube: "l", other: media("right"))
        case "rewind", "skip back", "go back 10 seconds", "rewind 10 seconds":
            return control(youtube: "j", other: media("left"))
        case "next video":
            return control(youtube: "shift+n", other: media("media_next"))
        default: return nil
        }
    }
}
