import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Private AppServices symbol used by macOS window managers to map an `AXUIElement`
/// directly to its WindowServer `CGWindowID`.
@_silgen_name("_AXUIElementGetWindow")
private nonisolated func _AXUIElementGetWindow(
    _ element: AXUIElement,
    _ windowID: UnsafeMutablePointer<CGWindowID>
) -> AXError

/// Thread-safe reference wrapper around an `AXUIElement`.
/// `AXUIElement` IPC calls are thread-safe in macOS Accessibility services.
nonisolated final class AXElementRef: @unchecked Sendable {
    let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }
}

/// Lightweight, immutable snapshot of a discovered macOS window for UI and state diffing.
nonisolated struct WindowSnapshot: Identifiable, Hashable, Sendable {
    let windowID: CGWindowID
    let pid: pid_t
    let bundleIdentifier: String?
    let appName: String
    let title: String
    /// Window bounds in AX/CG coordinates (top-left origin).
    let axFrame: CGRect
    let isMinimized: Bool
    let isFullScreen: Bool
    /// Lower numbers are closer to the front in the WindowServer stacking order; `nil` if off-screen.
    let zOrderIndex: Int?

    var id: CGWindowID { windowID }

    var displayTitle: String {
        title.isEmpty ? appName : title
    }
}

/// Typed wrapper around an Accessibility window element (`AXUIElement`).
nonisolated struct AXWindow: @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t

    init(element: AXUIElement, pid: pid_t) {
        self.element = element
        self.pid = pid
    }

    /// Resolves the underlying `CGWindowID` for this `AXUIElement`.
    var windowID: CGWindowID? {
        var identifier: CGWindowID = 0
        let status = _AXUIElementGetWindow(element, &identifier)
        guard status == .success, identifier != 0 else {
            return nil
        }
        return identifier
    }

    var title: String {
        copyAttribute(kAXTitleAttribute) as String? ?? ""
    }

    var role: String? {
        copyAttribute(kAXRoleAttribute)
    }

    var subrole: String? {
        copyAttribute(kAXSubroleAttribute)
    }

    var isMinimized: Bool {
        copyAttribute(kAXMinimizedAttribute) as Bool? ?? false
    }

    var isFullScreen: Bool {
        copyAttribute("AXFullScreen") as Bool? ?? false
    }

    var isMain: Bool {
        copyAttribute(kAXMainAttribute) as Bool? ?? false
    }

    /// Filters out sheets, popovers, system dialogs, tooltips, and invisible helper windows.
    var isStandardWindow: Bool {
        role == kAXWindowRole && subrole == kAXStandardWindowSubrole
    }

    var position: CGPoint? {
        guard let value: AXValue = copyAXValueAttribute(kAXPositionAttribute) else {
            return nil
        }
        var point = CGPoint.zero
        guard AXValueGetType(value) == .cgPoint,
              AXValueGetValue(value, .cgPoint, &point) else {
            return nil
        }
        return point
    }

    var size: CGSize? {
        guard let value: AXValue = copyAXValueAttribute(kAXSizeAttribute) else {
            return nil
        }
        var size = CGSize.zero
        guard AXValueGetType(value) == .cgSize,
              AXValueGetValue(value, .cgSize, &size) else {
            return nil
        }
        return size
    }

    /// Window frame in AX/CG coordinates (top-left origin).
    var axFrame: CGRect? {
        guard let position, let size else { return nil }
        return CGRect(origin: position, size: size)
    }

    @discardableResult
    func setPosition(_ point: CGPoint) -> AXError {
        var mutablePoint = point
        guard let value = AXValueCreate(.cgPoint, &mutablePoint) else {
            return .failure
        }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }

    @discardableResult
    func setSize(_ size: CGSize) -> AXError {
        var mutableSize = size
        guard let value = AXValueCreate(.cgSize, &mutableSize) else {
            return .failure
        }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }

    /// Applies an AX frame using the `position -> size -> position` sequence required when
    /// moving windows across displays with differing bounds or menu bar constraints.
    @discardableResult
    func setFrame(_ axFrame: CGRect) -> AXError {
        let firstPositionError = setPosition(axFrame.origin)
        let sizeError = setSize(axFrame.size)
        let secondPositionError = setPosition(axFrame.origin)

        if secondPositionError == .success {
            return sizeError
        }
        return firstPositionError != .success ? firstPositionError : secondPositionError
    }

    /// Brings this window to the front and activates its owning application.
    @discardableResult
    func raiseAndActivate() -> AXError {
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raiseError = AXUIElementPerformAction(element, kAXRaiseAction as CFString)

        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate()
        }

        return raiseError
    }

    /// Triggers the window's native close button if exposed via Accessibility.
    @discardableResult
    func close() -> AXError {
        var rawCloseButton: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            kAXCloseButtonAttribute as CFString,
            &rawCloseButton
        )
        guard status == .success, let rawCloseButton,
              CFGetTypeID(rawCloseButton) == AXUIElementGetTypeID() else {
            return status == .success ? .failure : status
        }
        let closeButton = unsafeBitCast(rawCloseButton, to: AXUIElement.self)
        return AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
    }

    /// Minimizes or restores the window via `kAXMinimizedAttribute`.
    @discardableResult
    func setMinimized(_ minimized: Bool) -> AXError {
        AXUIElementSetAttributeValue(
            element,
            kAXMinimizedAttribute as CFString,
            minimized ? kCFBooleanTrue : kCFBooleanFalse
        )
    }

    // MARK: - Attribute Helpers

    private func copyAttribute<T>(_ attribute: String) -> T? {
        var rawValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue)
        guard status == .success else { return nil }
        return rawValue as? T
    }

    private func copyAXValueAttribute(_ attribute: String) -> AXValue? {
        var rawValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue)
        guard status == .success, let rawValue,
              CFGetTypeID(rawValue) == AXValueGetTypeID() else {
            return nil
        }
        return unsafeBitCast(rawValue, to: AXValue.self)
    }
}
