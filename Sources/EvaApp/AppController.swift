// The notch app and its wiring.
import AppKit
import EvaAccessibility
import EvaAgent
import EvaCore
import EvaDesktop
import EvaVoice

@MainActor func runGui(background: Bool) {
    guard let instance = Instance.claim(AppConfig.configPath()) else {
        // The running copy opens its command panel.
        print("Eva is already running.")
        return
    }
    let app = NSApplication.shared
    let controller = AppController(instance: instance, background: background)
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(controller) { app.run() }
}

@MainActor final class AppController: NSObject, NSApplicationDelegate {
    private let instance: Instance
    private let background: Bool
    private let settings: Settings
    /// Watches the user's keyboard and mouse when takeover is on.
    private var inputTap: InputTap?
    private let hub: SteeringHub
    private let voice: VoiceEngine
    private let runtime: EvaRuntime
    private let stopper: StopSequence

    private let model: NotchModel
    private let notch: NotchPanelController
    private let feed: StatusFeed
    private let menuBar = MenuBarItem()
    private let devLog = DevLog()
    private let commandPanel = CommandPanel()
    private let permissions = PermissionWindow()
    private var hotkey: GlobalHotkey?
    private var hotkeyProblem: String?
    private var tasks: [Task<Void, Never>] = []
    private var signals: [DispatchSourceSignal] = []
    private var askingForVoice = false
    /// The user turned the microphone on, so a voice error after this moment is worth showing. Until
    /// then the engine is starting and may still hold an older error.
    private var showVoiceErrorsFrom: Date?
    private var shownVoiceError: String?
    private var checkedForOpen = Date.distantPast
    private var quitting = false

    private var harness: AgentHarness { runtime.harness }

    init(instance: Instance, background: Bool) {
        self.instance = instance
        self.background = background
        let settings = Settings()
        let config = settings.current
        let hub = SteeringHub()
        let voice = VoiceEngine.start(config.voice, hub: hub, dependencies: .withoutPrompts)
        var runtime = EvaRuntime(hub: hub, config: config, showsCursor: true) { action, target, detail in
            // Respect the live setting even if it changed during the run through "Bypass all".
            if !settings.current.confirmDialogEnabled { return true }
            let request = ConfirmRequest(action: action, target: target, detail: detail)
            switch requestHumanConfirmationLive(request, voice: voice, hub: hub) {
            case .approved: return true
            case .denied: return false
            case .bypassAll:
                do { try settings.change { $0.confirmDialogEnabled = false } } catch {
                    appLog.warning("Could not save: \(error.localizedDescription, privacy: .public)")
                }
                return true
            }
        }
        let corrector = voice.corrector
        corrector.setInstalledApps(runtime.apps.search(nil, 200).map(\.name))
        runtime.harness = runtime.harness
            .withDomWatchFlag(runtime.watcher.activeFlag)
            .withContextSync { corrector.setVisibleLabels(windowTitle: $0, labels: $1) }

        self.settings = settings
        self.hub = hub
        self.voice = voice
        self.runtime = runtime
        stopper = runtime.stopSequence { voice.stopListening() }
        model = NotchModel(mode: config.notchMode)
        model.isHidden = config.hideNotch
        notch = NotchPanelController(model: model)
        let harness = runtime.harness
        feed = StatusFeed(model) {
            (harness.status(), voice.uiState, hub.isCancelled,
             harness.providers.startupStatus(for: settings.current.provider))
        }
        super.init()
    }

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = editingMenu()
        connectNotch()
        connectMenu()
        commandPanel.onSubmit = { [weak self] in self?.submit($0) }
        feed.onLook = { [weak self] in self?.looked(at: $0) }

        notch.show()
        menuBar.show()
        let voice = voice, harness = runtime.harness
        devLog.start(hub: hub, traces: runtime.traces, voice: { voice.uiState }, status: { harness.status() })
        registerHotkey()
        startLoops()
        signals = [SIGINT, SIGTERM].map { number in
            onSignal(number, queue: .main) {
                // Not from here: quitting waits for main-queue work, which this main-queue job would block.
                RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            }
        }

        if let problem = ProviderChoice.problem(settings.current) { say(problem) }
        if !background, !DesktopPermissions.current().complete { permissions.show() }
        feed.wake()
    }

    /// Eva was opened again from Finder or the Dock.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openCommandPanel()
        return false
    }

    private func connectNotch() {
        model.onToggleMicrophone = { [weak self] in self?.toggleMicrophone() }
        model.onStop = { [weak self] in
            self?.stopper.perform()
            self?.feed.wake()
        }
        // The app window comes in a later stage.
        model.onOpenCompanion = { [weak self] in self?.openCommandPanel() }
        model.onModeChange = { [weak self] mode in
            do { try self?.settings.change { $0.notchMode = mode } } catch { self?.say(error.localizedDescription) }
        }
    }

    private func connectMenu() {
        menuBar.state = { [weak self] in self?.menuState() ?? MenuState(provider: "Eva") }
        menuBar.onType = { [weak self] in self?.openCommandPanel() }
        // Through the model, so the notch acknowledges them.
        menuBar.onToggleMicrophone = { [weak self] in self?.model.toggleMicrophone() }
        menuBar.onStop = { [weak self] in self?.model.stop() }
        menuBar.onPermissions = { [weak self] in self?.permissions.show() }
        menuBar.onOpenLog = { NSWorkspace.shared.open(DevLog.path) }
        // Takes effect from the next task: each task reads the setting when it starts.
        menuBar.onTogglePointer = { [weak self] in try? self?.settings.change { $0.animateCursor.toggle() } }
    }

    private func menuState() -> MenuState {
        let config = settings.current, live = harness.status(), voice = voice.uiState
        return MenuState(
            provider: config.modelPillLabel(),
            notes: [
                live.statusText, ProviderChoice.problem(config), live.networkPrompt,
                voice.ready ? nil : voice.lastError.map { "Voice is off: \($0)" }, hotkeyProblem,
            ].compactMap { $0 },
            shortcut: hotkey == nil ? nil : config.hotkeys.toggleNotch,
            listening: voice.listening, canStop: live.running || voice.listening,
            permissionsMissing: !DesktopPermissions.current().complete,
            showsPointer: config.animateCursor)
    }

    private func registerHotkey() {
        let shortcut = settings.current.hotkeys.toggleNotch
        do {
            hotkey = try GlobalHotkey(Hotkey.parse(shortcut)) { [weak self] in self?.model.toggleMicrophone() }
        } catch {
            hotkeyProblem = "Shortcut \(shortcut) is unavailable: \(error.localizedDescription)"
            appLog.warning("\(self.hotkeyProblem ?? "", privacy: .public)")
        }
    }

    // MARK: Background work

    private func startLoops() {
        let harness = harness, settings = settings, providers = runtime.providers
        let wake: @Sendable () -> Void = { [weak self] in onMain { self?.feed.wake() } }
        providers.setStartupNotify(wake)

        // Pre-warm the active provider and a standby session, so the first turn starts at once.
        tasks.append(Task.detached {
            let config = settings.current
            do {
                try await providers.forAccount(config.accountId(config.provider)).warmUpSession(
                    config.provider, model: config.model, effort: config.reasoningEffort, systemPrompt: systemPrompt())
            } catch {
                appLog.warning("Background warm-up skipped: \(error.localizedDescription, privacy: .public)")
            }
        })

        // A quiet network check, so weak or no internet shows in the notch and clears by itself.
        tasks.append(Task.detached {
            try? await Task.sleep(for: .seconds(2))
            var lastBadge: String?
            while !Task.isCancelled {
                var pause = 30
                let config = settings.current
                if config.networkHealthMonitoring {
                    let snap = await harness.refreshNetworkStatus(config, force: false)
                    if snap.isOffline { pause = 5 }
                    if snap.notchBadge != lastBadge {
                        lastBadge = snap.notchBadge
                        wake()
                    }
                }
                try? await Task.sleep(for: .seconds(pause))
            }
        })

        let stopper = stopper
        let onEscape: @Sendable () -> Void = { [weak self] in
            // Stops from here: the main thread may be busy.
            stopper.perform()
            onMain {
                self?.model.showStopFeedback()
                self?.feed.wake()
            }
        }
        // Read once: changing the setting takes effect the next time Eva starts.
        let takeover = settings.current.takeoverEnabled
        if takeover { inputTap = startInputTap(settings.current.hotkeys, onStop: onEscape) }
        let esc = EscMonitor(takeover: takeover, isRunning: { harness.status().running }, onStop: onEscape)
        let loop = SteeringLoop<AgentRunOutcome>(
            isRunning: { harness.status().running },
            prepare: {
                await harness.prepareForActivation(settings.current)
                wake()
            },
            lastStop: { stopper.lastStop },
            willRun: { [weak self] in
                esc.begin()
                onMain {
                    self?.feed.notice = nil
                    self?.feed.lastRunFailed = false
                    self?.feed.wake()
                    // The task still runs: Eva can answer and open things, but not use them.
                    if !AX.trusted() { self?.permissions.show() }
                }
            },
            run: { first, previous, events in
                // Keeps macOS from slowing down a background app during the task.
                let activity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep, reason: "Eva is working on a task")
                defer { ProcessInfo.processInfo.endActivity(activity) }
                return try await harness.runWithEvents(first, settings.current, resume: previous, events)
            },
            didRun: { [weak self] result in
                esc.end()
                var failed = true
                switch result {
                case .success(let outcome): failed = !outcome.success
                case .failure(let error):
                    harness.setStatusText("Error: \(error.localizedDescription)")
                    onMain { self?.say(error.localizedDescription) }
                }
                onMain {
                    self?.feed.lastRunFailed = failed
                    self?.feed.wake()
                }
            })
        // Subscribed here, so no event sent after launch is missed.
        let events = hub.subscribe()
        tasks.append(Task.detached { await loop.listen(to: events) })
    }

    // MARK: What the user does

    private func openCommandPanel() { commandPanel.show() }

    private func submit(_ line: String) {
        switch TypedCommand(line) {
        case .nothing: break
        case .stop: model.stop()
        case .send(let text, let words):
            if let problem = ProviderChoice.problem(settings.current) { return say(problem) }
            hub.send(.textFinal(text, words: words).inSession(nextSession()))
            feed.wake()
        }
    }

    private func toggleMicrophone() {
        guard !askingForVoice else { return }
        showVoiceErrorsFrom = nil
        let config = settings.current.voice
        switch MicrophoneStep.next(
            listening: voice.isListening, enabled: config.enabled, engineReady: voice.uiState.ready,
            setup: VoiceSetup.status(),
            canAsk: Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        ) {
        case .stop: voice.stopListening()
        case .start: startListening()
        case .loadAndStart:
            voice.reload(config)
            startListening()
        case .explain(let reason): say(voiceOffMessage(reason))
        case .askPermission:
            askingForVoice = true
            Task {
                defer { askingForVoice = false }
                do {
                    try await VoiceSetup.requestPermissions()
                    voice.reload(config)
                    startListening()
                } catch {
                    say(voiceOffMessage(error.localizedDescription))
                }
            }
        }
        feed.wake()
    }

    private func startListening() {
        voice.startListening()
        showVoiceErrorsFrom = Date().addingTimeInterval(StatusFeed.settle)
        shownVoiceError = nil
        // Read the screen and check the provider while the user starts to speak.
        hub.send(.prepareSession(""))
        feed.wake()
    }

    /// Shows a message in the notch, like a reply.
    private func say(_ text: String) {
        feed.notice = AppNotice(text: text, date: Date())
        feed.wake()
    }

    private func looked(at state: VoiceUiState) {
        if let from = showVoiceErrorsFrom, from < Date(), !state.listening, !state.reloading, let error = state.lastError, error != shownVoiceError {
            shownVoiceError = error
            say(voiceOffMessage(error))
        }
        guard Date().timeIntervalSince(checkedForOpen) >= StatusFeed.idle * 0.9 else { return }
        checkedForOpen = Date()
        if instance.openRequested() { openCommandPanel() }
    }

    // MARK: Quit

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        // Lets go of held keys and mouse buttons before the process ends.
        stopper.perform()
        hotkey?.release()
        voice.shutdown()
        feed.stop()
        notch.close()
        menuBar.close()
        devLog.stop()
        runtime.cursor?.shutdown()
        tasks.forEach { $0.cancel() }

        let harness = harness, providers = runtime.providers, instance = instance
        let shutdown = Task.detached {
            for _ in 0..<20 where harness.status().running { try? await Task.sleep(for: .milliseconds(50)) }
            emergencyReleaseAllInputs()
            await providers.shutdownAll()
        }
        Task {
            // A provider that hangs must not keep Eva open.
            let done = AsyncStream<Void> { stream in
                Task.detached {
                    await shutdown.value
                    stream.finish()
                }
                Task.detached {
                    try? await Task.sleep(for: .seconds(4))
                    stream.finish()
                }
            }
            for await _ in done {}
            instance.release()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
