// Keeps the notch in step with the agent and the microphone.
import EvaAgent
import EvaCore
import EvaProviders
import EvaVoice
import Foundation

/// Something the app itself has to say. The notch shows it like a reply.
struct AppNotice: Equatable, Sendable {
    var text: String
    var date: Date
}

extension NotchActivity {
    init(_ activity: Activity) {
        self = switch activity {
        case .idle: .idle
        case .startingCli: .startingCli
        case .reading: .reading
        case .thinking: .thinking
        case .acting: .acting
        case .watching: .watching
        case .verifying: .verifying
        }
    }
}

extension NotchStatus {
    init(_ live: LiveStatus, cancelled: Bool, failed: Bool, cliStartup: String?, notice: AppNotice?) {
        self.init()
        activity = NotchActivity(live.activity)
        running = live.running
        self.cancelled = cancelled
        self.failed = failed && !live.running && !cancelled
        goal = live.goal
        thinkingText = live.thinkingText
        toolText = live.toolText
        outputText = live.outputText
        outputUpdatedAt = live.outputUpdatedAt
        actionFlash = live.actionFlash.map { ActionFlash(label: $0.label, last: $0.last) }
        offlineRetry = live.offlineRetry
        networkBadge = live.networkBadge
        self.cliStartup = cliStartup
        if let notice, !live.running, live.outputUpdatedAt.map({ $0 < notice.date }) ?? true {
            outputText = notice.text
            outputUpdatedAt = notice.date
            self.failed = true
        }
    }
}

/// Neither the agent nor the voice engine reports changes, so this looks at them: often while something
/// moves, rarely while Eva rests. `wake()` looks at once.
@MainActor final class StatusFeed {
    static let active: TimeInterval = 0.05
    /// Finds what nobody announced, such as the speech model being unloaded.
    static let idle: TimeInterval = 1.5
    /// How long it keeps looking often after `wake()`. The microphone needs a moment to start.
    static let settle: TimeInterval = 2

    static func interval(running: Bool, listening: Bool, starting: Bool, sinceWake: TimeInterval) -> TimeInterval {
        running || listening || starting || sinceWake < settle ? active : idle
    }

    var notice: AppNotice?
    /// The last run ended in an error.
    var lastRunFailed = false
    /// Runs with every look.
    var onLook: (VoiceUiState) -> Void = { _ in }

    private let model: NotchModel
    private let read: () -> (live: LiveStatus, voice: VoiceUiState, cancelled: Bool, cliStartup: String?)
    private var woken = Date.distantPast
    private var timer: Timer?

    init(
        _ model: NotchModel,
        read: @escaping () -> (live: LiveStatus, voice: VoiceUiState, cancelled: Bool, cliStartup: String?)
    ) {
        self.model = model
        self.read = read
    }

    func wake() {
        woken = Date()
        look()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func look() {
        let now = read()
        model.status = NotchStatus(
            now.live, cancelled: now.cancelled, failed: lastRunFailed, cliStartup: now.cliStartup, notice: notice)
        model.voice = now.voice
        onLook(now.voice)

        let interval = Self.interval(
            running: now.live.running, listening: now.voice.listening,
            starting: now.voice.reloading || now.cliStartup != nil, sinceWake: Date().timeIntervalSince(woken))
        timer?.invalidate()
        let next = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
        next.tolerance = interval / 5
        // Also runs while a menu is open.
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }
}
