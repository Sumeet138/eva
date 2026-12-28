// Shown at launch while Accessibility or Screen Recording is missing.
import AppKit
import EvaAccessibility
import EvaDesktop
import SwiftUI

struct DesktopPermissions: Equatable {
    var accessibility: Bool
    var screenRecording: Bool

    var complete: Bool { accessibility && screenRecording }

    /// Never shows a system prompt.
    static func current() -> DesktopPermissions {
        DesktopPermissions(accessibility: AX.trusted(), screenRecording: canRecordScreen())
    }
}

enum PermissionPane: String {
    case accessibility = "Privacy_Accessibility"
    case screenRecording = "Privacy_ScreenCapture"

    var url: URL { URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")! }
}

@MainActor private final class PermissionModel: ObservableObject {
    @Published var state = DesktopPermissions.current()

    func open(_ pane: PermissionPane) {
        // Asking is what puts Eva in the list of that pane.
        switch pane {
        case .accessibility: AX.requestAccess()
        case .screenRecording: requestScreenRecording()
        }
        NSWorkspace.shared.open(pane.url)
    }
}

private struct PermissionRow: View {
    let title: String
    let reason: String
    let granted: Bool
    let open: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? Color.green : Color.secondary)
                .font(.title2)
                .accessibilityLabel(granted ? "Allowed" : "Not allowed yet")
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if !granted { Button("Open Settings", action: open) }
        }
    }
}

private struct PermissionView: View {
    @ObservedObject var model: PermissionModel
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Eva needs two permissions to work in your apps").font(.title3.bold())
            PermissionRow(
                title: "Accessibility",
                reason: "Lets Eva read buttons and text in your apps, and click and type for you. Without it Eva cannot do tasks.",
                granted: model.state.accessibility) { model.open(.accessibility) }
            PermissionRow(
                title: "Screen Recording",
                reason: "Lets Eva look at the screen when an app does not describe itself. macOS applies it after you quit and open Eva again.",
                granted: model.state.screenRecording) { model.open(.screenRecording) }
            HStack {
                Text("Press Esc at any time to stop a task.").foregroundStyle(.secondary)
                Spacer()
                Button(model.state.complete ? "Done" : "Later", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 500)
    }
}

@MainActor final class PermissionWindow: NSObject, NSWindowDelegate {
    private let model = PermissionModel()
    private var window: NSWindow?
    private var timer: Timer?

    func show() {
        model.state = .current()
        // Already there: do not take the focus again.
        if window?.isVisible == true { return }
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: PermissionView(model: model) { [weak self] in self?.window?.close() }))
            // The title is how the agent recognises its own windows.
            window.title = "Eva"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        // The system does not say when a permission changes.
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let model = self?.model else { return }
                let now = DesktopPermissions.current()
                if now != model.state { model.state = now }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }
}
