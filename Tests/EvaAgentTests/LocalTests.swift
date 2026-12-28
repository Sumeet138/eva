import EvaAccessibility
import EvaCore
import Testing
@testable import EvaAgent

private func words(_ text: String) -> Int { text.splitWhitespace().count }
private func partial(_ text: String) -> SteerEvent { .voicePartial(text, delta: text, words: words(text)) }
private func said(_ text: String) -> SteerEvent { .voiceFinal(text, words: words(text)) }

@Suite struct LocalTests {
    @Test func locationQuestionsHighlightOneVisibleMatchWithoutOpeningIt() throws {
        func make(_ name: String, _ top: Int) -> UiNode {
            UiNode(id: "e\(top)", role: "item", name: name, rect: Rect(left: 12, top: top, right: 252, bottom: top + 24), isEnabled: true)
        }
        var snap = UiSnapshot(nodes: [
            make("Report.pdf", 10), make("Report.pdf.bak", 40), make("Your payment is due on Friday", 70),
        ])
        for goal in ["Show me where the file Report.pdf is", "Where is report.pdf?", "Can you point to the Report.pdf file?"] {
            let launch = try #require(Local.pointOut(goal, snap), "\(goal)")
            #expect(launch.tool == "annotate_screen")
            #expect(launch.args["id"] == "e10")
        }
        for goal in [
            "Where is 'payment' written?", "Show me where it says payment is due", "Show me where payment is written",
            "Where does it say Friday?",
        ] { #expect(Local.pointOut(goal, snap)?.args["id"] == "e70", "\(goal)") }
        snap.nodes.append(make("Payment history", 100))
        for goal in [
            "Where is payment written", "Where is pay", "Open Report.pdf", "Where is missing.pdf",
            "Show me where report.pdf is and open it",
        ] { #expect(Local.pointOut(goal, snap) == nil, "\(goal)") }
    }

    @Test func launchOnlyExactGoals() {
        #expect(Local.launch("Uh again you open Youtube.") != nil)
        #expect(Local.launch("Uh, can you open Google Docs.")?.args["url"] == "https://docs.new")
        #expect(Local.launch("open youtube and find music") == nil)
        #expect(Local.launch("do not open YouTube") == nil)
        #expect(Local.launch("open youtube.example") == nil)
        #expect(Local.playback("pause it", UiSnapshot()) == nil)
    }

    @Test func launchAtAClearClauseBoundary() throws {
        let yt = try #require(Local.earlyLaunch(partial("Open YouTube and"), nil))
        let open = try #require(Local.launch("Open YouTube"))
        #expect(yt.tool == open.tool && yt.args == open.args)
        #expect(yt.hasTrailingClause)

        let docsMid = try #require(Local.earlyLaunch(partial("Uh, can you open Google Docs and"), nil))
        #expect(docsMid.tool == "open_url")
        #expect(docsMid.args["url"] == "https://docs.new")
        #expect(docsMid.hasTrailingClause)

        let docsFull = try #require(Local.earlyLaunch(said("Open docs and type what's up"), nil))
        #expect(docsFull.tool == "open_url")
        #expect(docsFull.args["url"] == "https://docs.new")
        #expect(docsFull.hasTrailingClause)

        let blenderComma = try #require(Local.earlyLaunch(said("Open Blender, delete the cube"), nil))
        #expect(blenderComma.tool == "open_app")
        #expect(blenderComma.args["app"] == "blender")
        #expect(blenderComma.hasTrailingClause)

        let fileUrl = try #require(Local.earlyLaunch(said("Open file:///C:/Temp/Form.html and fill Full Name"), nil))
        #expect(fileUrl.tool == "open_url")
        #expect(fileUrl.args["url"] == "file:///C:/Temp/Form.html")
        #expect(fileUrl.hasTrailingClause)

        #expect(Local.earlyLaunch(partial("Open YouTube Music"), nil) == nil)
        #expect(Local.earlyLaunch(partial("Open my account"), nil) == nil)
        #expect(Local.earlyLaunch(partial("Don't open YouTube"), nil) == nil)
    }

    @Test func fastPathsScrollNavAndYoutubeVideoQueries() throws {
        let sc = try #require(Local.earlyLaunch(said("Can you scroll down?"), nil))
        #expect(sc.tool == "scroll")
        #expect(sc.args["direction"] == "down")
        #expect(!sc.hasTrailingClause)

        let scUp = try #require(Local.earlyLaunch(said("Please scroll back up."), nil))
        #expect(scUp.tool == "scroll")
        #expect(scUp.args["direction"] == "up")
        #expect(scUp.args["amount"] == 7)

        let scLot = try #require(Local.earlyLaunch(said("Scroll back up a lot"), nil))
        #expect(scLot.args["amount"] == 12)

        let yt = try #require(Local.earlyLaunch(said("Can you open sky dive's launch video on youtube?"), nil))
        #expect(yt.tool == "open_url")
        #expect(yt.args["url"] == "https://www.youtube.com/results?search_query=sky+dive%27s+launch+video")
        #expect(yt.hasTrailingClause)

        let ytPut = try #require(Local.earlyLaunch(said("Put a youtube video about rust async"), nil))
        #expect(ytPut.tool == "open_url")
        #expect(ytPut.args["url"] == "https://www.youtube.com/results?search_query=rust+async")
        #expect(ytPut.hasTrailingClause)

        let ytSearch = try #require(Local.earlyLaunch(said("Search youtube for blender donut"), nil))
        #expect(ytSearch.tool == "open_url")
        #expect(!ytSearch.hasTrailingClause)

        // Partial "Search youtube for..." waits until utterance finishes so query isn't cut off
        #expect(Local.earlyLaunch(partial("Search youtube for blender"), nil) == nil)

        let back = try #require(Local.earlyLaunch(said("Go back"), nil))
        #expect(back.tool == "hotkey")
        #expect(back.args["keys"] == .string(Local.back))

        let browserQ = try #require(Local.earlyLaunch(said("Can you open Krillian on my browser?"), nil))
        #expect(browserQ.tool == "open_url")
        #expect(browserQ.args["url"] == "https://krillion.io/")
        #expect(!browserQ.hasTrailingClause)

        let browserOther = try #require(Local.earlyLaunch(said("Can you open zombocom on my browser?"), nil))
        #expect(browserOther.tool == "open_url")
        #expect(browserOther.args["url"] == "https://www.google.com/search?q=zombocom")

        let excal = try #require(Local.earlyLaunch(said("Open excalidraw"), nil))
        #expect(excal.args["url"] == "https://excalidraw.com/")

        let bare = try #require(Local.earlyLaunch(said("Open krea.ai"), nil))
        #expect(bare.args["url"] == "https://krea.ai")

        let dl = try #require(Local.earlyLaunch(said("Can you open my file explorer and go to downloads"), nil))
        #expect(dl.tool == "open_path")
        #expect(dl.args["path"] == "Downloads")
        #expect(!dl.hasTrailingClause)

        let chess = try #require(Local.earlyLaunch(said("Cool so can you go to chess.com"), nil))
        #expect(chess.args["url"] == "https://www.chess.com/")

        let li = try #require(Local.earlyLaunch(said("But can you open LinkedIn"), nil))
        #expect(li.args["url"] == "https://www.linkedin.com/")

        let g = try #require(Local.earlyLaunch(said("Search rust async on google"), nil))
        #expect(g.args["url"] == "https://www.google.com/search?q=rust+async")

        let br = try #require(Local.earlyLaunch(said("Ok, can you open my browser?"), nil))
        #expect(br.tool == "window_control")
        #expect(br.args["title"] == "browser")

        let kr = try #require(Local.earlyLaunch(said("Can you open grillian in this."), nil))
        #expect(kr.tool == "open_url")
        #expect(kr.args["url"] == "https://krillion.io/")
    }

    @Test func disambiguatesGoBackHistoryVsGoBackToTargetAndBlocksPartialAltLeft() throws {
        // CRITICAL: Mid-sentence partial "Now go back." MUST NOT fire alt+left!
        #expect(Local.earlyLaunch(partial("Now go back."), nil) == nil)
        #expect(Local.earlyLaunch(partial("Go back"), nil) == nil)
        // Partial STT mishearing "Now go back to our screen" MUST NOT fire!
        #expect(Local.earlyLaunch(partial("Now go back to our"), nil) == nil)
        #expect(Local.earlyLaunch(said("Now go back to our screen"), nil) == nil)

        // Finalized pure "Now go back." or "Go back to the previous page" DOES use alt+left
        let hist = try #require(Local.earlyLaunch(said("Now go back."), nil))
        #expect(hist.tool == "hotkey")
        #expect(hist.args["keys"] == .string(Local.back))
        let prevPg = try #require(Local.earlyLaunch(said("Go back to the previous page"), nil))
        #expect(prevPg.tool == "hotkey")
        #expect(prevPg.args["keys"] == .string(Local.back))

        // "Now go back to WhatsApp." MUST route to switch_tab (never alt+left, never blind duplicate open_url!)
        let wa = try #require(Local.earlyLaunch(said("Now go back to WhatsApp."), nil))
        #expect(wa.tool == "switch_tab")
        #expect(wa.args["target"] == "whatsapp")
        #expect(wa.args["fallback_url"] == "https://web.whatsapp.com/")
        #expect(!wa.hasTrailingClause)

        // Multi-clause "Go back to WhatsApp and message Saim" switches tab immediately and continues!
        let waMulti = try #require(Local.earlyLaunch(said("Go back to WhatsApp and message Saim"), nil))
        #expect(waMulti.tool == "switch_tab")
        #expect(waMulti.args["target"] == "whatsapp")
        #expect(waMulti.hasTrailingClause)

        // Returning to desktop app or browser works too, and NEVER targets Eva itself!
        let paint = try #require(Local.earlyLaunch(said("Switch back to Paint"), nil))
        #expect(paint.tool == "switch_tab")
        #expect(paint.args["fallback_app"] == "paint")
        let br = try #require(Local.earlyLaunch(said("Go back to my browser"), nil))
        #expect(br.tool == "window_control")
        #expect(br.args["title"] == "browser")
        #expect(Local.earlyLaunch(said("Go back to Eva"), nil) == nil)

        // Demo-grade generalized mid-sentence launches:
        let lofi = try #require(Local.earlyLaunch(said("Open lofi music in YouTube"), nil))
        #expect(lofi.tool == "open_url")
        #expect(lofi.args["url"] == "https://www.youtube.com/results?search_query=lofi+music")
        #expect(lofi.hasTrailingClause)

        let bl = try #require(Local.earlyLaunch(said("Now make it in Blender"), nil))
        #expect(bl.tool == "open_app")
        #expect(bl.args["app"] == "blender")
        #expect(bl.hasTrailingClause)

        let krPlay = try #require(Local.earlyLaunch(said("Play Krillion for me and guess the hardest things"), nil))
        #expect(krPlay.tool == "switch_tab")
        #expect(krPlay.args["target"] == "krillion")
        #expect(krPlay.hasTrailingClause)

        // Single-letter "go to x" on partial speech must NOT launch x.com (prefix of "xcalidraw"!)
        #expect(Local.earlyLaunch(partial("go to x"), nil) == nil)
        let xFinal = try #require(Local.earlyLaunch(said("go to x"), nil))
        #expect(xFinal.args["url"] == "https://x.com/")
        let xcali = try #require(Local.earlyLaunch(said("go to xcalidraw"), nil))
        #expect(xcali.args["url"] == "https://excalidraw.com/")
        // Finalized bare well-known site ("LinkedIn.") fast-switches locally in <50ms!
        let bareLi = try #require(Local.earlyLaunch(said("LinkedIn."), nil))
        #expect(bareLi.tool == "switch_tab")
        #expect(bareLi.args["fallback_url"] == "https://www.linkedin.com/")

        // Instant <20ms mini-actions (edit, zoom, tabs, scroll, volume, media)
        #expect(Local.earlyLaunch(said("Undo"), nil)?.args["keys"] == .string(Local.key("z")))
        #expect(Local.earlyLaunch(said("Redo that"), nil)?.args["keys"] == .string(Local.redo))
        #expect(Local.earlyLaunch(said("Copy that"), nil)?.args["keys"] == .string(Local.key("c")))
        #expect(Local.earlyLaunch(said("Paste here"), nil)?.args["keys"] == .string(Local.key("v")))
        #expect(Local.earlyLaunch(said("Zoom in"), nil)?.args["keys"] == .string(Local.key("+")))
        #expect(Local.earlyLaunch(said("Next tab"), nil)?.args["keys"] == "ctrl+tab")
        #expect(Local.earlyLaunch(said("Page down"), nil)?.args["keys"] == "pagedown")
        #expect(Local.earlyLaunch(said("Volume up"), nil)?.args["keys"] == "volume_up")

        // Playback mini-actions work across Spotify/YouTube/general media players
        let spotify = UiSnapshot(window: WindowInfo(title: "Spotify", processName: "Spotify.exe"))
        #expect(Local.playback("Pause", spotify)?.args["keys"] == "media_play_pause")
        #expect(Local.playback("Play", spotify)?.args["keys"] == "media_play_pause")
        #expect(Local.playback("Mute", spotify)?.args["keys"] == "volume_mute")
        #expect(Local.playback("Skip forward", spotify)?.args["keys"] == "right")
    }

    @Test func russianCommandsUseTheSameLocalActions() throws {
        for (text, tool, trailing) in [
            ("Открой калькулятор.", "open_app", false),
            ("Открой загрузки.", "open_path", false),
            ("Прокрути вниз.", "scroll", false),
            ("Закрой вкладку", "hotkey", false),
            ("Вернись в YouTube", "switch_tab", false),
            ("Открой YouTube и найди урок по гитаре.", "open_url", true),
            ("Открой блокнот, потом напиши привет", "open_app", true),
        ] {
            let launch = try #require(Local.earlyLaunch(said(text), nil), "\(text)")
            #expect(launch.tool == tool && launch.hasTrailingClause == trailing, "\(text)")
        }
        for text in ["Нарисуй дом и дерево", "Открой видео про котов", "Не открывай калькулятор"] {
            #expect(Local.earlyLaunch(said(text), nil) == nil, "\(text)")
        }
    }

    @Test func launchesImmediatelyThroughCoherePausePunctuationAndClicksVisibleButton() throws {
        // Exact Cohere 2 live partial transcripts from real logs
        let docs = try #require(Local.earlyLaunch(partial("Can you? Okay, can you? Open docs and"), nil))
        #expect(docs.tool == "open_url")
        #expect(docs.args["url"] == "https://docs.new")
        #expect(docs.hasTrailingClause)

        let yt = try #require(Local.earlyLaunch(partial("Okay, uh, can you open a YouTube?"), nil))
        #expect(yt.tool == "open_url")
        #expect(yt.args["url"] == "https://www.youtube.com/")

        let ttt = try #require(Local.earlyLaunch(partial("Uh, can you open? uh, tic-tac-toe on browser and"), nil))
        #expect(ttt.tool == "open_url")
        #expect(ttt.args["url"] == "https://www.google.com/search?q=tic+tac+toe")
        #expect(ttt.hasTrailingClause)

        let snap = UiSnapshot(nodes: [UiNode(
            id: "e56", role: "btn", name: "Show full message", rect: Rect(left: 100, top: 200, right: 220, bottom: 230),
            isEnabled: true)])
        let button = try #require(Local.clickVisibleButton("Uh, can you show full message?", snap))
        #expect(button.tool == "click")
        #expect(button.args["id"] == "e56")
        #expect(Local.earlyLaunch(said("play tic-tac-toe for me"), nil)?.args["url"]
            == "https://www.google.com/search?q=tic+tac+toe")
    }
}
