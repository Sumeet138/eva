import AppKit
import Combine
import EvaDesktop
import SwiftUI

/// Owns the notch's panel: puts it over the camera housing, follows the pointer and the screens.
@MainActor final class NotchPanelController {
    private static let hoverDelay = Duration.milliseconds(120)

    private let model: NotchModel
    private var panel: NSPanel?
    private var screenFrame = CGRect.zero
    private var monitors: [Any] = []
    private var subscriptions: Set<AnyCancellable> = []
    private var hoverTask: Task<Void, Never>?

    /// Shows nothing until `show()`.
    init(model: NotchModel) {
        self.model = model
    }

    /// Puts the notch on screen, unless `model.isHidden`. Call once the app is running.
    func show() {
        guard panel == nil else { return }
        // The title is how the agent recognises its own windows.
        let panel = newPanel("Eva Dynamic Notch")
        let host = NotchHostingView(rootView: NotchView(model: model))
        // The panel's size is ours to set, not the content's.
        host.sizingOptions = []
        host.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: host))
        panel.contentView = host
        self.panel = panel
        layout()
        watchPointer()

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.layout() }
            .store(in: &subscriptions)
        model.$isHidden.removeDuplicates()
            .sink { [weak self] hidden in self?.setHidden(hidden) }
            .store(in: &subscriptions)
        // The notch can open or close under a pointer that rests.
        model.$shown.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateClickThrough() }
            .store(in: &subscriptions)
    }

    /// Takes the notch down for good and stops following the pointer.
    func close() {
        hoverTask?.cancel()
        subscriptions.removeAll()
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        panel?.close()
        panel = nil
    }

    // MARK: Screen

    private func layout() {
        // The screen with the camera, else the one with the menu bar.
        let screens = NSScreen.screens
        guard let panel, let screen = screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? screens.first else { return }
        screenFrame = screen.frame
        model.housing = NotchHousing(
            cameraTop: screen.safeAreaInsets.top, left: screen.auxiliaryTopLeftArea,
            right: screen.auxiliaryTopRightArea, menuBar: screen.frame.maxY - screen.visibleFrame.maxY)
        panel.setFrame(NotchLayout.rect(NotchLayout.panelSize(model.housing), on: screenFrame), display: true)
        updateClickThrough()
    }

    private func setHidden(_ hidden: Bool) {
        if hidden {
            endHover()
            panel?.orderOut(nil)
        } else {
            panel?.orderFrontRegardless()
        }
    }

    // MARK: Pointer

    /// Other apps' events come through the global monitor, the panel's own through the local one.
    private func watchPointer() {
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .mouseEntered, .mouseExited]
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: moves.union([.rightMouseDown, .rightMouseUp])) {
            [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return handled ? nil : event
        }
        monitors = [global, local].compactMap { $0 }
    }

    /// Returns whether the event ends here.
    private func handle(_ event: NSEvent) -> Bool {
        guard event.type == .rightMouseDown || event.type == .rightMouseUp else {
            pointerMoved()
            return false
        }
        guard event.window === panel else { return false }
        if event.type == .rightMouseUp { model.toggleMode() }
        return true
    }

    private var notchRect: CGRect {
        NotchLayout.rect(NotchLayout.size(model.shown, model.housing), on: screenFrame)
    }

    private var pointer: NotchPointer {
        NotchPointer(at: NSEvent.mouseLocation, notch: notchRect, expanded: model.shown.expanded)
    }

    private func pointerMoved() {
        guard !model.isHidden else { return }
        lookAtPointer()
        switch pointer {
        case .inside:
            model.isHovered = true
        case .outside:
            if NSEvent.pressedMouseButtons == 0 { endHover() }
        case .opening:
            guard hoverTask == nil else { break }
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: Self.hoverDelay)
                guard let self, !Task.isCancelled else { return }
                self.hoverTask = nil
                if self.pointer != .outside { self.model.isHovered = true }
            }
        }
        updateClickThrough()
    }

    private func endHover() {
        hoverTask?.cancel()
        hoverTask = nil
        model.isHovered = false
    }

    /// Only the open notch takes clicks. The transparent rest of the panel never does.
    private func updateClickThrough() {
        let ignores = pointer != .inside
        if panel?.ignoresMouseEvents != ignores { panel?.ignoresMouseEvents = ignores }
    }

    private func lookAtPointer() {
        let notch = notchRect
        let center = NotchLayout.mascotCenter(model.housing, expanded: model.shown.expanded)
        model.gaze.look(NotchLayout.gaze(
            from: CGPoint(x: notch.minX + center.x, y: notch.maxY - center.y), to: NSEvent.mouseLocation))
    }
}

private final class NotchHostingView: NSHostingView<NotchView> {
    // Eva is usually in the background, so the first click has to count.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
