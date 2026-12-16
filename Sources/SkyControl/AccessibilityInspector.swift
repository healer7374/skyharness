import AppKit
import ApplicationServices
import Foundation
import SkyCore

/// Reads macOS Accessibility (`AXUIElement`) trees from the frontmost application
/// while strictly redacting `AXSecureTextField` (password) values.
public struct AccessibilityInspector: Sendable {
    public static let messagingTimeoutSeconds: Float = 0.35

    public init() {}

    public static func hasPermission(prompt: Bool = false) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func captureFrontmostWindow(
        displayGeometry: DisplayGeometry,
        maxDepth: Int = 7,
        maxNodes: Int = 220
    ) -> AXWindowSnapshot? {
        guard Self.hasPermission(prompt: false) else {
            return nil
        }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let systemWide = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(systemWide, Self.messagingTimeoutSeconds)
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeoutSeconds)

        let windowElement: AXUIElement? =
            copyElementAttribute(appElement, attribute: kAXFocusedWindowAttribute)
            ?? firstWindow(of: appElement)
        if let windowElement {
            _ = AXUIElementSetMessagingTimeout(windowElement, Self.messagingTimeoutSeconds)
        }

        var counter = 0
        let rootNode: AXElementNode? = windowElement.map { window in
            extractNode(
                from: window,
                displayGeometry: displayGeometry,
                depth: 0,
                maxDepth: maxDepth,
                maxNodes: maxNodes,
                counter: &counter
            )
        }

        let windowTitle = windowElement.flatMap { copyStringAttribute($0, attribute: kAXTitleAttribute) }

        return AXWindowSnapshot(
            appName: app.localizedName ?? "Unknown",
            bundleIdentifier: app.bundleIdentifier,
            processID: pid,
            windowTitle: windowTitle,
            capturedAt: Date(),
            root: rootNode,
            totalNodeCount: counter
        )
    }

    /// Returns the currently keyboard-focused UI element across the system, used by
    /// `SafetyPolicyEngine` to block typing into `AXSecureTextField` password inputs.
    public func focusedElement(displayGeometry: DisplayGeometry) -> AXElementNode? {
        guard Self.hasPermission(prompt: false) else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(systemWide, Self.messagingTimeoutSeconds)
        guard let focused = copyElementAttribute(systemWide, attribute: kAXFocusedUIElementAttribute) else {
            return nil
        }
        _ = AXUIElementSetMessagingTimeout(focused, Self.messagingTimeoutSeconds)
        var counter = 0
        return extractNode(
            from: focused,
            displayGeometry: displayGeometry,
            depth: 0,
            maxDepth: 0,
            maxNodes: 1,
            counter: &counter
        )
    }

    // MARK: - Recursive Extraction

    private func extractNode(
        from element: AXUIElement,
        displayGeometry: DisplayGeometry,
        depth: Int,
        maxDepth: Int,
        maxNodes: Int,
        counter: inout Int
    ) -> AXElementNode {
        let nodeID = "ax-\(counter)"
        counter += 1

        let role = copyStringAttribute(element, attribute: kAXRoleAttribute) ?? "AXUnknown"
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute)
        let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"

        let title = truncated(copyStringAttribute(element, attribute: kAXTitleAttribute))
        let descriptionText = truncated(copyStringAttribute(element, attribute: kAXDescriptionAttribute))
        // Security invariant: never inspect values of password / secure text fields.
        let valuePreview: String? = isSecure ? nil : truncated(copyStringValuePreview(element))

        let isEnabled = copyBoolAttribute(element, attribute: kAXEnabledAttribute) ?? true
        let isFocused = copyBoolAttribute(element, attribute: kAXFocusedAttribute) ?? false
        let frame = extractNormalizedFrame(element, displayGeometry: displayGeometry)
        let actions = copyActionNames(element)

        var childrenNodes: [AXElementNode] = []
        if depth < maxDepth && counter < maxNodes {
            let children = copyChildren(element)
            for child in children {
                if counter >= maxNodes { break }
                let childNode = extractNode(
                    from: child,
                    displayGeometry: displayGeometry,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    maxNodes: maxNodes,
                    counter: &counter
                )
                childrenNodes.append(childNode)
            }
        }

        return AXElementNode(
            id: nodeID,
            role: role,
            subrole: subrole,
            title: title,
            descriptionText: descriptionText,
            valuePreview: valuePreview,
            frame: frame,
            isEnabled: isEnabled,
            isFocused: isFocused,
            isSecureTextField: isSecure,
            actions: actions,
            children: childrenNodes
        )
    }

    private func firstWindow(of appElement: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value)
        guard status == .success, let array = value as? [AXUIElement] else {
            return nil
        }
        return array.first
    }

    private func copyElementAttribute(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let raw = value, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(raw, to: AXUIElement.self)
    }

    private func copyChildren(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        guard status == .success, let children = value as? [AXUIElement] else {
            return []
        }
        return children
    }

    private func copyStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let text = value as? String, !text.isEmpty else {
            return nil
        }
        return text
    }

    private func copyStringValuePreview(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        guard status == .success else { return nil }
        if let string = value as? String, !string.isEmpty {
            return string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    private func copyBoolAttribute(_ element: AXUIElement, attribute: String) -> Bool? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let number = value as? NSNumber else {
            return nil
        }
        return number.boolValue
    }

    private func copyActionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        let status = AXUIElementCopyActionNames(element, &names)
        guard status == .success, let list = names as? [String] else {
            return []
        }
        return list
    }

    private func extractNormalizedFrame(
        _ element: AXUIElement,
        displayGeometry: DisplayGeometry
    ) -> NormalizedRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else {
            return nil
        }

        var point = CGPoint.zero
        var size = CGSize.zero
        let axPos = unsafeDowncast(posVal, to: AXValue.self)
        let axSize = unsafeDowncast(sizeVal, to: AXValue.self)
        guard AXValueGetValue(axPos, .cgPoint, &point),
              AXValueGetValue(axSize, .cgSize, &size),
              size.width > 0,
              size.height > 0
        else {
            return nil
        }
        return CoordinateMapper.globalCGRectToNormalized(
            CGRect(origin: point, size: size),
            in: displayGeometry
        )
    }

    private func truncated(_ text: String?, maxLength: Int = 80) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= maxLength { return trimmed }
        return String(trimmed.prefix(maxLength)) + "…"
    }
}
