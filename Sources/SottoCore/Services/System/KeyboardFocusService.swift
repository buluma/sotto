import AppKit
import ApplicationServices

/// Where a simulated key press would land at one moment.
public struct KeyboardFocus: @unchecked Sendable {
    let processID: pid_t
    let control: AXUIElement?
    let controlTakesText: Bool
    let window: AXUIElement?

    public init(
        processID: pid_t, control: AXUIElement? = nil, controlTakesText: Bool = false, window: AXUIElement? = nil
    ) {
        self.processID = processID
        self.control = control
        self.controlTakesText = controlTakesText
        self.window = window
    }

    /// Compares the most specific part that was known when this focus was read: the text
    /// field, else the window, else only the app. Browsers and Electron apps can expose
    /// their fields late, so a focused control that takes no text is not compared.
    public func isUnchanged(in current: KeyboardFocus?) -> Bool {
        guard let current, current.processID == processID else { return false }
        if controlTakesText, let control {
            return current.control.map { CFEqual($0, control) } ?? false
        }
        if let window {
            return current.window.map { CFEqual($0, window) } ?? false
        }
        return true
    }
}

public protocol KeyboardFocusProviding: Sendable {
    @MainActor
    func frontmostProcessID() -> pid_t?
    func currentFocus() async -> KeyboardFocus?
}

public struct KeyboardFocusService: KeyboardFocusProviding {
    private static let messagingTimeout: Float = 0.5
    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    public init() {}

    @MainActor
    public func frontmostProcessID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// Accessibility reads wait on the other app, so they stay off the main actor.
    public func currentFocus() async -> KeyboardFocus? {
        guard let processID = await frontmostProcessID() else { return nil }
        let app = AXUIElementCreateApplication(processID)
        let control = Self.element(app, kAXFocusedUIElementAttribute)
        let role = control.flatMap { Self.attribute($0, kAXRoleAttribute) as? String }
        let window = Self.element(app, kAXFocusedWindowAttribute)
        // An app keeps its own focused control after it leaves the front.
        guard await frontmostProcessID() == processID else { return nil }
        return KeyboardFocus(
            processID: processID, control: control,
            controlTakesText: role.map(Self.textRoles.contains) ?? false, window: window)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value as AnyObject, to: AXUIElement.self)
    }
}
