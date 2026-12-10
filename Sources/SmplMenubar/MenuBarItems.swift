import AppKit
import ApplicationServices

/// Finds an app's menu bar item through Accessibility and opens it, the way a click would.
/// Needs the Accessibility permission; without it nothing is pressed and the caller falls back
/// to leaving the items revealed for the person to click.
///
/// Each app lists its menu bar items as the children of its `AXExtrasMenuBar`. Control Center's
/// items (Wi‑Fi, Sound, Focus) all belong to `com.apple.controlcenter`, told apart by their
/// `AXIdentifier` (`com.apple.menuextra.wifi` and so on). An item only has a usable frame once
/// it's on screen, so a freshly revealed one is polled for until it shows up.
@MainActor
enum MenuBarItems {
    /// Whether this app may use Accessibility. With `prompt`, macOS asks once and opens System Settings.
    static func isTrusted(prompt: Bool) -> Bool {
        // The literal is kAXTrustedCheckOptionPrompt, a C global Swift 6 won't read from here.
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }

    /// Waits up to `timeout` for one of `owners`' items to be on screen, then opens it.
    /// `module` narrows Control Center's items to one (`module:WiFi`). Reports whether it pressed.
    static func press(owners: Set<String>, module: String?, timeout: TimeInterval, done: @escaping @MainActor (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func attempt() {
            if let item = find(owners: owners, module: module) {
                done(open(item))
            } else if Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { attempt() } }
            } else {
                done(false)
            }
        }
        attempt()
    }

    /// The first of the owners' items that's on screen.
    private static func find(owners: Set<String>, module: String?) -> AXUIElement? {
        let screens = screenRects()
        // An app that's stuck shouldn't stall the menu bar. Set on the system-wide element, it's
        // the default for every element this app asks about, including each app's items.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier, owners.contains(id) else { continue }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            guard let bar = value(element, "AXExtrasMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID() else { continue }
            let items = value(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []
            for item in items {
                if let module, !matches(item, module: module) { continue }
                guard let rect = frame(of: item), rect.width > 0,
                      screens.contains(where: { $0.intersects(rect) }) else { continue }
                return item
            }
        }
        return nil
    }

    /// Presses the item; for one that doesn't take a press, clicks the middle of it instead.
    private static func open(_ item: AXUIElement) -> Bool {
        if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { return true }
        guard let rect = frame(of: item) else { return false }
        let point = CGPoint(x: rect.midX, y: rect.midY)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            else { return false }
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    /// Words Control Center uses in its items' identifiers, by module name, where they differ from it.
    private static let moduleWords: [String: [String]] = [
        "FocusModes": ["focus"],
        "UserSwitcher": ["user"],
        "ScreenMirroring": ["screenmirroring", "airplay"],
        "MusicRecognition": ["musicrecognition", "shazam"],
        "KeyboardBrightness": ["keyboardbrightness"],
    ]

    private static func matches(_ item: AXUIElement, module: String) -> Bool {
        let name = String(module.dropFirst(ControlCenterModules.prefix.count))
        let words = moduleWords[name] ?? [name.lowercased()]
        let identifier = (value(item, kAXIdentifierAttribute) as? String ?? "").lowercased()
            .filter { $0.isLetter || $0 == "." }
        return words.contains { identifier.contains($0) }
    }

    /// The item's frame in screen coordinates with the origin at the top left of the main screen.
    private static func frame(of item: AXUIElement) -> CGRect? {
        guard let position = value(item, kAXPositionAttribute), let size = value(item, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// Every screen in the same coordinates as `frame(of:)`.
    private static func screenRects() -> [CGRect] {
        let mainTop = NSScreen.screens.first?.frame.maxY ?? 0
        return NSScreen.screens.map { screen in
            CGRect(x: screen.frame.minX, y: mainTop - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
        }
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }
}
