import EvaCore
import EvaVoice
import Foundation

/// Holds what the notch displays and reports what the user does with it. The app feeds it the
/// agent's and the microphone's state. It publishes only when something visible changes.
@MainActor final class NotchModel: ObservableObject {
    @Published private(set) var shown: NotchPresentation
    /// Closes the notch and takes it off the screen.
    @Published var isHidden = false
    /// Set by the panel for the current screen.
    @Published var housing = NotchHousing.plain(menuBar: 24) { didSet { refresh() } }
    /// Apart from the rest because it changes many times a second while listening.
    let meter = NotchMeter()
    let gaze = NotchGaze()

    /// The agent's live status.
    var status: NotchStatus {
        get { input.status }
        set { input.status = newValue }
    }
    /// The microphone's state, straight from the voice engine.
    var voice: VoiceUiState {
        get { input.voice }
        set {
            input.voice = newValue
            meter.show(newValue.listening ? newValue.waveform : [])
        }
    }
    var mode: NotchMode {
        get { input.mode }
        set { input.mode = newValue }
    }
    /// The pointer rests on the notch.
    var isHovered: Bool {
        get { input.hovered }
        set { input.hovered = newValue }
    }

    var onToggleMicrophone: () -> Void = {}
    /// Stop everything: release held inputs, cancel the task and stop listening.
    var onStop: () -> Void = {}
    /// The user hid the current reply.
    var onHideReply: () -> Void = {}
    var onOpenCompanion: () -> Void = {}
    /// The mode has changed and should be saved.
    var onModeChange: (NotchMode) -> Void = { _ in }

    private var input = NotchInput() { didSet { if input != oldValue { refresh() } } }
    private let clock: () -> Date
    private var wakeTask: Task<Void, Never>?

    init(mode: NotchMode = .compact, clock: @escaping () -> Date = Date.init) {
        self.clock = clock
        input.mode = mode
        shown = NotchPresentation(input, housing: .plain(menuBar: 24), now: clock())
    }

    deinit { wakeTask?.cancel() }

    // MARK: What the user does

    /// A click anywhere but on a control: starts the microphone while Eva rests, else switches mode.
    func activate() {
        if input.isBusy(at: clock()) { toggleMode() } else { toggleMicrophone() }
    }

    func toggleMicrophone() {
        input.micFeedbackUntil = clock().addingTimeInterval(NotchInput.micFeedback)
        onToggleMicrophone()
    }

    func stop() {
        showStopFeedback()
        onStop()
    }

    /// Acknowledges a stop that did not come through the notch, such as Esc.
    func showStopFeedback() {
        input.dismissedReply = input.status.outputUpdatedAt
        input.stopFeedbackUntil = clock().addingTimeInterval(NotchInput.stopFeedback)
        input.micFeedbackUntil = nil
    }

    func hideReply() {
        input.dismissedReply = input.status.outputUpdatedAt
        onHideReply()
    }

    func toggleMode() {
        input.mode = input.mode.toggled
        onModeChange(input.mode)
    }

    // MARK: Updating

    /// Recomputes what is shown, then sleeps until the next moment it changes by itself.
    func refresh() {
        let now = clock()
        let next = NotchPresentation(input, housing: housing, now: now)
        if next != shown { shown = next }

        wakeTask?.cancel()
        wakeTask = input.nextChange(after: now).map { date in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(date.timeIntervalSince(now) + 0.01))
                if !Task.isCancelled { self?.refresh() }
            }
        }
    }
}

/// The microphone's level, always 16 bars, newest last.
@MainActor final class NotchMeter: ObservableObject {
    @Published private(set) var levels = [Float](repeating: 0, count: 16)

    func show(_ waveform: [Float]) {
        let next = (0..<16).map { $0 < waveform.count ? min(max(waveform[$0], 0), 1) : 0 }
        if next != levels { levels = next }
    }
}

/// Where the mascot looks.
@MainActor final class NotchGaze: ObservableObject {
    @Published private(set) var direction = CGSize.zero

    func look(_ next: CGSize) {
        if next != direction { direction = next }
    }
}
