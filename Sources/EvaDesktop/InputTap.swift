// Listens to the person's keyboard and mouse while a task runs, and tells `InputOwnership`.
import AppKit
import CoreGraphics
import EvaCore
import os

private let tapLog = Logger(subsystem: "eva", category: "input-tap")

/// An event tap on a thread of its own, so a busy main thread never delays input for the whole Mac.
/// It only looks: every event goes on unchanged.
public final class InputTap: @unchecked Sendable {
    public struct Hooks: Sendable {
        /// True for the shortcut that opens Eva. Pressing it hands control back.
        public var isHandBack: @Sendable (_ keyCode: Int64, _ flags: CGEventFlags) -> Bool
        /// True for Eva's other shortcuts, which are not the person taking over.
        public var isOwnShortcut: @Sendable (_ keyCode: Int64, _ flags: CGEventFlags) -> Bool
        /// True when the point is on one of Eva's own controls.
        public var ownsPoint: @Sendable (CGPoint) -> Bool
        /// The second Esc. Called off the tap's thread.
        public var onStop: @Sendable () -> Void

        public init(
            isHandBack: @escaping @Sendable (Int64, CGEventFlags) -> Bool = { _, _ in false },
            isOwnShortcut: @escaping @Sendable (Int64, CGEventFlags) -> Bool = { _, _ in false },
            ownsPoint: @escaping @Sendable (CGPoint) -> Bool = { _ in false },
            onStop: @escaping @Sendable () -> Void
        ) {
            self.isHandBack = isHandBack
            self.isOwnShortcut = isOwnShortcut
            self.ownsPoint = ownsPoint
            self.onStop = onStop
        }
    }

    private let hooks: Hooks
    private let lock = NSLock()
    private var port: CFMachPort?
    private var runLoop: CFRunLoop?
    /// Keys typed into Eva's own windows are for Eva.
    private let appActive = AtomicFlag(false)
    private var observers: [NSObjectProtocol] = []

    private init(_ hooks: Hooks) { self.hooks = hooks }

    /// Turns takeover on and starts listening. Without the tap the key poll still stops Eva on two
    /// presses of Esc, but the person's mouse and typing go unnoticed.
    public static func start(_ hooks: Hooks) -> InputTap {
        let tap = InputTap(hooks)
        InputOwnership.shared.setEnabled(true)
        tap.watchActivation()
        let thread = Thread { tap.run() }
        thread.name = "eva-input-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        return tap
    }

    public func stop() {
        InputOwnership.shared.setEnabled(false)
        let (port, runLoop) = lock.withLock { () -> (CFMachPort?, CFRunLoop?) in
            defer {
                self.port = nil
                self.runLoop = nil
            }
            return (self.port, self.runLoop)
        }
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        if let runLoop { CFRunLoopStop(runLoop) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    private func watchActivation() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) {
                [appActive] _ in appActive.store(true)
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) {
                [appActive] _ in appActive.store(false)
            },
        ]
    }

    private func run() {
        let kinds: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
        let mask = kinds.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, context in
                if let context {
                    Unmanaged<InputTap>.fromOpaque(context).takeUnretainedValue().handle(type, event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            tapLog.error("Could not create the input tap; takeover is off, two presses of Esc still stop Eva")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        let loop = CFRunLoopGetCurrent()
        lock.withLock {
            self.port = port
            self.runLoop = loop
        }
        CFRunLoopAddSource(loop, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        CFRunLoopRun()
        CFRunLoopRemoveSource(loop, source, .commonModes)
    }

    /// Runs for every key and mouse event on the Mac, so it does as little as possible.
    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = lock.withLock({ port }) { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        if event.getIntegerValueField(.eventSourceUserData) == evaEventStamp { return }
        let ownership = InputOwnership.shared
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            ownership.note(.moved(
                dx: Double(event.getIntegerValueField(.mouseEventDeltaX)),
                dy: Double(event.getIntegerValueField(.mouseEventDeltaY))))
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            ownership.note(.click, exempt: isForEva() || hooks.ownsPoint(event.location))
        case .scrollWheel:
            ownership.note(.scroll, exempt: isForEva() || hooks.ownsPoint(event.location))
        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            if hooks.isHandBack(code, flags) {
                ownership.note(.handBack)
                return
            }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let exempt = isForEva() || hooks.isOwnShortcut(code, flags)
            if ownership.note(.key(code: code, isRepeat: isRepeat), exempt: exempt) == .stop {
                DispatchQueue.global(qos: .userInteractive).async(execute: hooks.onStop)
            }
        case .keyUp:
            ownership.note(.keyUp(code: event.getIntegerValueField(.keyboardEventKeycode)))
        default:
            // Modifier keys alone begin Eva's shortcuts and are not taking over.
            break
        }
    }

    /// Input while Eva's own window has the keyboard, or while its Confirm card waits for an answer.
    private func isForEva() -> Bool { appActive.load() || confirmDialogHwnd() != 0 }
}
