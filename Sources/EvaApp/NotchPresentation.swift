// What the notch shows for a given state. Pure functions of plain values, so they can be tested
// without a window.
import AppKit
import EvaCore
import EvaVoice

/// What the agent is doing. Explicit, so provider text cannot change the activity indicator.
enum NotchActivity: Equatable, Sendable {
    case idle, startingCli, reading, thinking, acting, watching, verifying
}

/// The agent's live status, as plain values.
struct NotchStatus: Equatable, Sendable {
    struct ActionFlash: Equatable, Sendable {
        var label: String
        /// When the latest action of the burst began.
        var last: Date
    }

    var activity = NotchActivity.idle
    var running = false
    /// A stop was requested and the task has not ended yet.
    var cancelled = false
    /// The last task ended in an error. Turns the mascot and the check mark red.
    var failed = false
    var goal = ""
    var thinkingText = ""
    var toolText = ""
    var outputText = ""
    /// When `outputText` arrived. Also identifies the reply that "Hide" dismisses.
    var outputUpdatedAt: Date?
    var actionFlash: ActionFlash?
    var offlineRetry: String?
    var networkBadge: String?
    /// "Starting Codex CLI…" while the active provider's CLI is booting.
    var cliStartup: String?
}

/// Everything the notch's appearance depends on.
struct NotchInput: Equatable {
    /// How long a reply holds the detailed notch open.
    static let replyHold: TimeInterval = 14
    /// How long an action title stays up after the last action of a burst.
    static let actionHold: TimeInterval = 1.62
    static let micFeedback: TimeInterval = 1.4
    static let stopFeedback: TimeInterval = 0.8

    var status = NotchStatus()
    var voice = VoiceUiState()
    var mode = NotchMode.compact
    var hovered = false
    var dismissedReply: Date?
    var micFeedbackUntil: Date?
    var stopFeedbackUntil: Date?

    /// Any newer reply replaces a hidden one. Cancel notices never open the notch.
    var replyIsVisible: Bool {
        let text = status.outputText.trimmed()
        guard !text.isEmpty, !["cancelled by user.", "stopped by user."].contains(text.asciiLowercased()) else {
            return false
        }
        return status.outputUpdatedAt != nil && status.outputUpdatedAt != dismissedReply
    }

    /// Whether a reply holds the notch open: until hidden in compact mode, for a while in detailed.
    func replyIsActive(at now: Date) -> Bool {
        guard replyIsVisible, let arrived = status.outputUpdatedAt else { return false }
        return mode == .compact || now.timeIntervalSince(arrived) < Self.replyHold
    }

    /// Whether a click on the body belongs to what is shown. Otherwise it toggles the microphone.
    func isBusy(at now: Date) -> Bool {
        status.running || voice.listening || replyIsActive(at: now)
    }

    /// The next moment the notch changes by itself, so nothing has to poll.
    func nextChange(after now: Date) -> Date? {
        [
            micFeedbackUntil, stopFeedbackUntil,
            status.actionFlash?.last.addingTimeInterval(Self.actionHold),
            mode == .detailed ? status.outputUpdatedAt?.addingTimeInterval(Self.replyHold) : nil,
        ].compactMap { $0 }.filter { $0 > now }.min()
    }

    fileprivate var startupLabel: String? {
        status.cliStartup ?? (voice.reloading ? "Loading speech model…" : nil)
    }

    fileprivate var speaking: Bool {
        voice.listening
            && (!voice.partialTranscript.trimmed().isEmpty || voice.rmsLevel > 0.014
                || voice.waveform.contains { $0 > 0.18 })
    }

    fileprivate var speech: String {
        if !voice.partialTranscript.isEmpty { return voice.partialTranscript }
        if status.running, !status.goal.isEmpty { return status.goal }
        if !voice.lastHeard.isEmpty { return voice.lastHeard }
        return status.goal
    }
}

enum NotchPhase: Equatable {
    case startingCli, networkAlert, speaking, listening, muted, stopped
    case thinking, verifying, acting, reading, watching, done, failed
}

struct NotchPresentation: Equatable {
    struct Row: Equatable, Identifiable {
        var id: String { title }
        var title: String
        var text: String
        var isActive = false
        var isPlaceholder = false
        /// When the reply arrived, in local time.
        var clock: String?
    }

    var expanded: Bool
    var compact: Bool
    var phase: NotchPhase
    var label: String
    /// Follows the label in compact mode.
    var detail: String
    /// Live words are cut at the start, so the newest stay in view.
    var detailIsLive: Bool
    var transcript: String
    var transcriptIsFinal: Bool
    /// The status badge of the detailed notch.
    var badge: String?
    var rows: [Row]
    /// The action being performed, shown large over the rows.
    var actionTitle: String?
    /// The compact notch's reply drawer. Empty when closed.
    var replyLines: [String]
    var listening: Bool
    var stopIsVisible: Bool
    var stopIsFlashing: Bool
    var networkTrouble: Bool
    var mood: EvaMascot.Mood

    init(_ input: NotchInput, housing: NotchHousing, now: Date) {
        let status = input.status, voice = input.voice
        let startup = input.startupLabel
        let booting = startup != nil || status.activity == .startingCli
        let replyActive = input.replyIsActive(at: now)
        let stopping = input.stopFeedbackUntil.map { now < $0 } ?? false
        let speech = input.speech
        let reply = NotchText.flat(status.outputText)
        let clock = reply.isEmpty ? nil : status.outputUpdatedAt.map { NotchText.clock($0) }

        expanded = input.hovered || status.running || voice.listening || replyActive || booting || stopping
            || (input.micFeedbackUntil.map { now < $0 } ?? false)
        // A CLI starting in the background while idle never needs the full notch.
        compact = input.mode == .compact || (booting && !input.isBusy(at: now))
        listening = voice.listening
        stopIsFlashing = stopping
        stopIsVisible = status.running || voice.listening || stopping
        networkTrouble = status.offlineRetry != nil || status.networkBadge != nil

        (phase, label, detail) = Self.phase(input, startup: startup, reply: reply, stopping: stopping)
        let showsDrawer = compact && input.replyIsVisible
        let partial = voice.partialTranscript.trimmed()
        detailIsLive = phase == .speaking
        if voice.listening, !partial.isEmpty {
            detail = partial
            detailIsLive = true
        } else if showsDrawer, phase == .done || phase == .failed {
            detail = clock ?? ""
        }
        replyLines = showsDrawer
            ? NotchText.wrap(
                status.outputText, font: NotchLayout.replyFont, width: NotchLayout.compactTextWidth(housing),
                maxLines: NotchLayout.replyMaxLines)
            : []

        if stopping {
            transcript = "Stopped"
        } else if !voice.listening, !status.running {
            transcript = "Muted"
        } else {
            transcript = speech.isEmpty ? "Listening…" : NotchText.flat(speech)
        }
        transcriptIsFinal = !stopping && stopIsVisible && !speech.isEmpty && partial.isEmpty

        let resting = [.muted, .stopped, .done, .failed].contains(phase)
        badge = resting ? nil : label
        let active: Int? =
            switch phase {
            case .startingCli, .networkAlert, .thinking, .verifying: 0
            case .reading, .acting, .watching: 1
            default: nil
            }
        let waiting = NotchText.withoutEllipsis(label) + "…"
        rows = [("Plan", status.thinkingText), ("Tools", status.toolText), ("Reply", status.outputText)]
            .enumerated().map { index, row in
                let text = NotchText.flat(row.1), isActive = index == active
                return Row(
                    title: row.0, text: text.isEmpty ? (isActive ? waiting : "—") : text,
                    isActive: isActive, isPlaceholder: text.isEmpty && !isActive,
                    clock: row.0 == "Reply" ? clock : nil)
            }

        // The pointer over the notch means someone is reading the rows.
        actionTitle = status.actionFlash.flatMap { flash in
            let shows = now < flash.last.addingTimeInterval(NotchInput.actionHold)
                && [.acting, .idle].contains(status.activity) && !input.hovered && !status.cancelled && !stopping
            return shows ? flash.label : nil
        }

        mood =
            switch phase {
            case .speaking, .listening: .listening
            case .startingCli, .thinking, .verifying, .reading, .watching: .thinking
            case .acting: .acting
            case .networkAlert: .failed
            case .done: replyActive ? .done : .idle
            case .failed: replyActive ? .failed : .idle
            case .muted, .stopped: .idle
            }
    }

    private static func phase(
        _ input: NotchInput, startup: String?, reply: String, stopping: Bool
    ) -> (NotchPhase, String, String) {
        let status = input.status
        if status.running, status.cancelled { return (.stopped, "Stopping…", "") }
        if stopping { return (.stopped, "Stopped", "") }
        let network = status.offlineRetry ?? status.networkBadge
        // Live progress always comes before a background warm-up.
        if let network, network.startsWith("Offline - retrying") { return (.networkAlert, network, "") }
        if status.running {
            switch status.activity {
            case .startingCli:
                let thinking = status.thinkingText
                let fallback =
                    thinking.containsText("agy") ? "Starting agy acp…"
                    : thinking.containsText("Codex") ? "Starting Codex CLI…"
                    : thinking.containsText("Claude") ? "Starting Claude CLI…" : "Starting CLI…"
                return (.startingCli, startup ?? fallback, "First start")
            case .thinking: return (.thinking, "Thinking", "")
            case .verifying: return (.verifying, "Verifying", "")
            case .acting:
                let tool = status.toolText.trimmed()
                return (.acting, "Acting", status.actionFlash?.label ?? NotchText.withoutEllipsis(tool))
            case .reading: return (.reading, "Reading", "")
            case .watching: return (.watching, "Watching", "")
            case .idle: return (.thinking, "Working", "")
            }
        }
        if input.speaking { return (.speaking, "Speaking", input.speech) }
        if let startup {
            // Only a CLI has a slow first start. The speech model reloads often.
            return (.startingCli, startup, status.cliStartup == nil ? "" : "First start")
        }
        if let network { return (.networkAlert, network, "") }
        if input.voice.listening { return (.listening, "Listening", "") }
        if !reply.isEmpty { return status.failed ? (.failed, "Failed", reply) : (.done, "Done", reply) }
        return (.muted, "Muted", "")
    }
}

// MARK: Text

enum NotchText {
    static func width(_ text: String, _ font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// One line of what may be several.
    static func flat(_ text: String) -> String { text.splitWhitespace().joined(separator: " ") }

    static func withoutEllipsis(_ text: String) -> String { text.strippingSuffix("…").map(String.init) ?? text }

    static func clock(_ date: Date, in zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let time = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", time.hour ?? 0, time.minute ?? 0, time.second ?? 0)
    }

    /// Keeps the end of the text, starting at a whole word when one is near.
    static func truncateTail(_ text: String, font: NSFont, width max: CGFloat) -> String {
        guard width(text, font) > max else { return text }
        var kept = text[...]
        while !kept.isEmpty, width("…" + kept, font) > max { kept = kept.dropFirst() }
        if let space = kept.prefix(16).firstIndex(where: \.isWhitespace) { kept = kept[space...] }
        return "…" + kept.drop(while: \.isWhitespace)
    }

    static func wrap(_ text: String, font: NSFont, width max: CGFloat, maxLines: Int) -> [String] {
        var lines: [String] = []
        for paragraph in text.textLines() {
            var line = ""
            for word in paragraph.splitWhitespace() {
                let candidate = line.isEmpty ? String(word) : line + " " + word
                if line.isEmpty || width(candidate, font) <= max {
                    line = candidate
                } else {
                    lines.append(line)
                    line = String(word)
                }
            }
            if !line.isEmpty { lines.append(line) }
            if lines.count > maxLines { break }
        }
        guard lines.count > maxLines else { return lines }
        lines.removeSubrange(maxLines...)
        if !lines[maxLines - 1].hasSuffix("…") { lines[maxLines - 1] += "…" }
        return lines
    }
}

// MARK: Layout

/// The camera housing, or the part of the menu bar that stands in for it on other displays.
struct NotchHousing: Equatable {
    var width: CGFloat
    var height: CGFloat
    var hasCamera: Bool

    /// Without a camera there is nothing to hide, so the resting notch is a small pill.
    static func plain(menuBar: CGFloat) -> NotchHousing {
        NotchHousing(width: 90, height: max(menuBar, 24), hasCamera: false)
    }

    /// `cameraTop` is the screen's top safe area, `left` and `right` the free areas beside the housing.
    init(cameraTop: CGFloat, left: CGRect?, right: CGRect?, menuBar: CGFloat) {
        guard cameraTop > 0 else {
            self = .plain(menuBar: menuBar)
            return
        }
        let gap = left.flatMap { left in right.map { $0.minX - left.maxX } } ?? 0
        self.init(width: gap > 0 ? gap : 190, height: cameraTop, hasCamera: true)
    }

    init(width: CGFloat, height: CGFloat, hasCamera: Bool) {
        self.width = width
        self.height = height
        self.hasCamera = hasCamera
    }
}

enum NotchLayout {
    /// Space beside the housing for the mascot and the status hint while resting.
    static let wing: CGFloat = 36
    static let restingEar: CGFloat = 6
    static let openEar: CGFloat = 14
    /// From the body's edge to its content.
    static let inset: CGFloat = 14
    static let statusHeight: CGFloat = 32
    static let transcriptHeight: CGFloat = 30
    static let rowHeight: CGFloat = 24
    static let bottomPadding: CGFloat = 10
    static let replyFont = NSFont.systemFont(ofSize: 12)
    static let replyLineHeight: CGFloat = 16
    static let replyMaxLines = 5
    static let replyPadding: CGFloat = 20
    /// Transparent space around the open notch for its shadow and the spring's overshoot.
    static let margin: CGFloat = 60

    /// The strip level with the camera. It carries the controls, so an open notch without
    /// a camera makes it tall enough for them.
    static func stripHeight(_ housing: NotchHousing, expanded: Bool) -> CGFloat {
        expanded && !housing.hasCamera ? max(housing.height, 36) : housing.height
    }

    static func compactWidth(_ housing: NotchHousing) -> CGFloat { max(372, housing.width + 180) }
    static func detailedWidth(_ housing: NotchHousing) -> CGFloat { max(500, housing.width + 300) }

    static func compactTextWidth(_ housing: NotchHousing) -> CGFloat {
        compactWidth(housing) - 2 * (openEar + inset)
    }

    static func replyHeight(lines: Int) -> CGFloat {
        lines == 0 ? 0 : CGFloat(lines) * replyLineHeight + replyPadding
    }

    static func size(_ shown: NotchPresentation, _ housing: NotchHousing) -> CGSize {
        guard shown.expanded else {
            return CGSize(width: housing.width + 2 * (wing + restingEar), height: housing.height)
        }
        return shown.compact
            ? compactSize(housing, lines: shown.replyLines.count)
            : CGSize(width: detailedWidth(housing), height: detailedHeight(housing))
    }

    static func compactSize(_ housing: NotchHousing, lines: Int) -> CGSize {
        // Beside a camera there is no room for words, so they go below it.
        let status = housing.hasCamera ? statusHeight : 0
        return CGSize(
            width: compactWidth(housing),
            height: stripHeight(housing, expanded: true) + status + replyHeight(lines: lines))
    }

    static func detailedHeight(_ housing: NotchHousing) -> CGFloat {
        stripHeight(housing, expanded: true) + (housing.hasCamera ? transcriptHeight : 0)
            + 3 * rowHeight + bottomPadding
    }

    /// Large enough for every state, so the panel never has to resize while it animates.
    static func panelSize(_ housing: NotchHousing) -> CGSize {
        let compact = compactSize(housing, lines: replyMaxLines)
        return CGSize(
            width: max(compact.width, detailedWidth(housing)) + 2 * margin,
            height: max(compact.height, detailedHeight(housing)) + margin)
    }

    /// Hangs from the top centre of the screen, in AppKit's bottom-left coordinates.
    static func rect(_ size: CGSize, on screen: CGRect) -> CGRect {
        CGRect(x: screen.midX - size.width / 2, y: screen.maxY - size.height, width: size.width, height: size.height)
    }

    /// The mascot's centre, from the notch's top left corner.
    static func mascotCenter(_ housing: NotchHousing, expanded: Bool) -> CGPoint {
        CGPoint(
            x: expanded ? openEar + inset + 12 : restingEar + wing / 2,
            y: stripHeight(housing, expanded: expanded) / 2)
    }

    /// Where the mascot looks: at a near pointer, else straight ahead. Rounded, so small
    /// movements do not redraw it.
    static func gaze(from mascot: CGPoint, to pointer: CGPoint) -> CGSize {
        let dx = pointer.x - mascot.x, dy = mascot.y - pointer.y
        guard hypot(dx, dy) < 320 else { return .zero }
        func axis(_ distance: CGFloat) -> CGFloat { (max(-1, min(1, distance / 160)) * 10).rounded() / 10 }
        return CGSize(width: axis(dx), height: axis(dy))
    }
}

/// What a pointer movement means for the notch.
enum NotchPointer: Equatable {
    /// Rest here a moment longer and the notch opens.
    case opening
    case inside
    case outside

    init(at pointer: CGPoint, notch: CGRect, expanded: Bool) {
        let reach: CGFloat = expanded ? 6 : 4
        // The top edge of the screen reports a pointer exactly on `maxY`, which `contains` leaves out.
        guard notch.insetBy(dx: -reach, dy: -reach).contains(pointer) else {
            self = .outside
            return
        }
        self = expanded ? .inside : .opening
    }
}
