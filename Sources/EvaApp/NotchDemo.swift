import AppKit

// `eva notch-demo` shows the notch on screen and walks it through its states with made-up
// data, so its look, hover, clicks and animation can be tried without the agent.

@MainActor final class NotchDemo: NSObject, NSApplicationDelegate {
    let model = NotchModel()
    var notch: NotchPanelController?
    var statusItem: NSStatusItem?
    var step = 0
    var waveTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let notch = NotchPanelController(model: model)
        self.notch = notch
        notch.show()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Eva demo"
        let menu = NSMenu()
        menu.addItem(withTitle: "Quit Eva notch demo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item

        model.onToggleMicrophone = { [weak self] in self?.setListening(!(self?.model.voice.listening ?? false)) }
        model.onStop = { [weak self] in
            self?.setListening(false)
            self?.model.status = NotchStatus()
        }
        model.onOpenCompanion = { NSSound.beep() }

        Timer.scheduledTimer(withTimeInterval: 4.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.advance() }
        }
    }

    func setListening(_ on: Bool) {
        var voice = model.voice
        voice.ready = true
        voice.listening = on
        if !on { voice.waveform = [Float](repeating: 0, count: 16) }
        model.voice = voice
        waveTimer?.invalidate()
        waveTimer = nil
        if on {
            waveTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    var voice = self.model.voice
                    voice.waveform = (0..<16).map { _ in Float.random(in: 0.05...0.9) }
                    self.model.voice = voice
                }
            }
        }
    }

    /// One made-up task from start to finish, then a rest so hovering can be tried.
    func advance() {
        step += 1
        let goal = "Draw a house with a red roof"
        var status = NotchStatus()
        status.goal = goal
        status.running = true
        switch step % 10 {
        case 1:
            setListening(true)
            status = NotchStatus()
        case 2:
            setListening(false)
            status.activity = .thinking
            status.thinkingText = "Opening Paint and choosing the brush."
        case 3:
            status.activity = .acting
            status.toolText = "open_app Paint"
            status.actionFlash = .init(label: "Opening Paint", last: Date())
        case 4:
            status.activity = .reading
            status.thinkingText = "Reading the canvas."
        case 5:
            status.activity = .acting
            status.toolText = "draw_strokes"
            status.actionFlash = .init(label: "Drawing the roof", last: Date())
        case 6:
            status.activity = .verifying
            status.thinkingText = "Checking the roof and windows against the canvas."
        case 7:
            status.running = false
            status.outputText = "Drew the house in Paint with a red roof and two windows."
            status.outputUpdatedAt = Date()
        case 8:
            status.running = false
            status.failed = true
            status.outputText = "Could not reach the model. Check your connection."
            status.outputUpdatedAt = Date()
        default:
            status = NotchStatus()
        }
        model.status = status
    }
}

@MainActor func runNotchDemo() {
    let demo = NotchDemo()
    let app = NSApplication.shared
    app.delegate = demo
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(demo) { app.run() }
}
