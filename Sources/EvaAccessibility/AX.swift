import ApplicationServices
import EvaCore

// Private, but the only exact link from an accessibility window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Thin helpers over the macOS Accessibility API, shared with `EvaDesktop`.
public enum AX {
    public static let accessHelp = "Accessibility permission is off. Open System Settings > Privacy & Security > Accessibility, enable the app running Eva (your terminal when started from one), then restart it."

    /// A hung app may not hold the worker longer than this per call.
    private static let callTimeoutSecs: Float = 0.45

    public static func trusted() -> Bool { AXIsProcessTrusted() }

    /// Shows the system permission prompt when access is missing.
    @discardableResult
    public static func requestAccess() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    public static func app(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, callTimeoutSecs)
        return app
    }

    public static func focusedAppPid() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, callTimeoutSecs)
        guard let app = element(system, "AXFocusedApplication") else { return nil }
        var pid: pid_t = 0
        return AXUIElementGetPid(app, &pid) == .success ? pid : nil
    }

    // MARK: Reading

    public static func get(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &out) == .success ? out : nil
    }

    /// Reads many attributes in one round trip. Missing ones come back as placeholder values.
    public static func getMany(_ el: AXUIElement, _ names: CFArray) -> [CFTypeRef] {
        var out: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, names, AXCopyMultipleAttributeOptions(rawValue: 0), &out)
        return err == .success ? out as? [CFTypeRef] ?? [] : []
    }

    public static func asElement(_ value: CFTypeRef) -> AXUIElement? {
        CFGetTypeID(value) == AXUIElementGetTypeID() ? unsafeDowncast(value, to: AXUIElement.self) : nil
    }

    public static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        get(el, name).flatMap(asElement)
    }

    public static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
        (get(el, name) as? [CFTypeRef] ?? []).compactMap(asElement)
    }

    /// Like `elements`, but never transfers more than `max` of a huge list.
    public static func elementsCapped(_ el: AXUIElement, _ name: String, max: Int) -> [AXUIElement] {
        var out: CFArray?
        guard AXUIElementCopyAttributeValues(el, name as CFString, 0, max, &out) == .success else { return [] }
        return (out as? [CFTypeRef] ?? []).compactMap(asElement)
    }

    /// Trimmed text, `nil` when empty or not a string.
    public static func asText(_ value: CFTypeRef) -> String? {
        guard CFGetTypeID(value) == CFStringGetTypeID(), let text = (value as? String)?.trimmed() else { return nil }
        return text.isEmpty ? nil : text
    }

    public static func text(_ el: AXUIElement, _ name: String) -> String? { get(el, name).flatMap(asText) }

    /// Only a real boolean, never a number.
    public static func asFlag(_ value: CFTypeRef) -> Bool? {
        guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self))
    }

    public static func flag(_ el: AXUIElement, _ name: String) -> Bool? { get(el, name).flatMap(asFlag) }

    /// Only a real number without a fraction, never a boolean.
    public static func asInt(_ value: CFTypeRef) -> Int? {
        guard CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
        var n: Int64 = 0
        return CFNumberGetValue(unsafeDowncast(value, to: CFNumber.self), .sInt64Type, &n) ? Int(n) : nil
    }

    /// Only a real number, never a boolean.
    public static func asDouble(_ value: CFTypeRef) -> Double? {
        guard CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
        var n = 0.0
        return CFNumberGetValue(unsafeDowncast(value, to: CFNumber.self), .float64Type, &n) ? n : nil
    }

    public static func asPoint(_ value: CFTypeRef) -> CGPoint? {
        var p = CGPoint.zero
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgPoint, &p) ? p : nil
    }

    public static func asSize(_ value: CFTypeRef) -> CGSize? {
        var s = CGSize.zero
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgSize, &s) ? s : nil
    }

    public static func rect(_ origin: CGPoint, _ size: CGSize) -> Rect {
        Rect(
            left: pixel(origin.x), top: pixel(origin.y),
            right: pixel(origin.x + size.width), bottom: pixel(origin.y + size.height))
    }

    /// Apps may report NaN or infinity, which `Int(_:)` traps on. Clamps instead.
    static func pixel(_ v: Double) -> Int {
        v.isNaN ? 0 : Int(min(max(v.rounded(), Double(Int32.min)), Double(Int32.max)))
    }

    public static func windowId(_ el: AXUIElement) -> Int? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(el, &id) == .success && id != 0 ? Int(id) : nil
    }

    // MARK: Acting

    @discardableResult
    public static func set(_ el: AXUIElement, _ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(el, name as CFString, value) == .success
    }

    @discardableResult
    public static func setFlag(_ el: AXUIElement, _ name: String, _ value: Bool) -> Bool {
        set(el, name, value ? kCFBooleanTrue : kCFBooleanFalse)
    }

    @discardableResult
    public static func perform(_ el: AXUIElement, _ action: String) -> AXError {
        AXUIElementPerformAction(el, action as CFString)
    }

    static func hasPress(_ el: AXUIElement) -> Bool {
        var out: CFArray?
        guard AXUIElementCopyActionNames(el, &out) == .success else { return false }
        return (out as? [String])?.contains("AXPress") ?? false
    }

    /// A press that opens a modal dialog does not return before the call times out, so that counts too.
    static func pressed(_ el: AXUIElement) -> Bool {
        [.success, .cannotComplete].contains(perform(el, "AXPress"))
    }
}
