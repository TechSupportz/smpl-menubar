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

    /// Bumped by every new pick and by `cancel()`, so a press still waiting gives up quietly.
    private static var generation = 0

    /// Stops any press still waiting for its item, e.g. because the person hid everything.
    static func cancel() { generation += 1 }

    /// Calls off any earlier press and returns a ticket for a new one, to pass to `press`.
    /// Taking it as soon as the person picks means a pick still waiting to press is replaced too.
    static func reserve() -> Int {
        cancel()
        return generation
    }

    /// Whether `ticket` is still the newest press, i.e. nothing has cancelled or replaced it.
    static func isCurrent(_ ticket: Int) -> Bool { ticket == generation }

    /// Waits up to `timeout` for the app's item to be on screen, then opens it. `app` is the app's
    /// bundle ID and `owners` every process that may hold its item (helpers included); `module`
    /// narrows Control Center's items to one (`module:WiFi`). Reports whether it pressed; a press
    /// that's cancelled or replaced by a newer one never reports.
    static func press(ticket: Int, app: String, owners: Set<String>, module: String?, timeout: TimeInterval,
                      done: @escaping @MainActor (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func attempt() {
            guard isCurrent(ticket) else { return }
            if let item = find(app: app, owners: owners, module: module, deadline: deadline) {
                done(open(item))
            } else if Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { attempt() } }
            } else {
                done(false)
            }
        }
        attempt()
    }

    /// The app's item, if it's on screen. The app's own process is looked at first. A helper's item
    /// is only taken when the helper shows exactly one, since a helper shared by several apps can't
    /// say which of its items is whose. Stops early once `deadline` passes, so an app that's stuck
    /// can't hold the menu bar up for long.
    private static func find(app: String, owners: Set<String>, module: String?, deadline: Date) -> AXUIElement? {
        let screens = screenRects()
        // Set on the system-wide element, it's the default for every element this app asks about,
        // including each app's items.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        let running = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier.map(owners.contains) ?? false }
        let ordered = running.filter { $0.bundleIdentifier == app } + running.filter { $0.bundleIdentifier != app }
        for process in ordered {
            guard Date() < deadline else { return nil }
            let element = AXUIElementCreateApplication(process.processIdentifier)
            guard let bar = value(element, "AXExtrasMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID() else { continue }
            let items = (value(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []).filter { item in
                module.map { matches(item, module: $0) } ?? true
            }
            // Counted on screen or off: a helper's lone visible item may still share it with others.
            let isHelper = module == nil && process.bundleIdentifier != app
            if isHelper, items.count != 1 { continue }
            let onScreen = items.first { item in
                guard let rect = frame(of: item), rect.width > 0 else { return false }
                return screens.contains { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) }
            }
            if let onScreen { return onScreen }
        }
        return nil
    }

    /// Presses the item. A menu opened by a press can keep the call waiting until the menu closes,
    /// so a timeout counts as pressed: clicking as well would close the menu again. Any other
    /// refusal gets a click instead: some items, like SwiftUI menu bar extras, turn the press down
    /// with a plain failure but open on a click.
    private static func open(_ item: AXUIElement) -> Bool {
        switch AXUIElementPerformAction(item, kAXPressAction as CFString) {
        case .success, .cannotComplete: return true
        default: return click(item)
        }
    }

    /// Clicks the middle of the item, after checking the item is still what's under that point:
    /// the bar may have shifted since it was found, and a stale point would open a neighbour.
    private static func click(_ item: AXUIElement) -> Bool {
        guard let rect = frame(of: item) else { return false }
        let point = CGPoint(x: rect.midX, y: rect.midY)
        guard screenRects().contains(where: { $0.contains(point) }), isItem(item, at: point) else { return false }
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            else { return false }
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    /// Whether the element under `point` is the item or something inside it.
    private static func isItem(_ item: AXUIElement, at point: CGPoint) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              var element = hit else { return false }
        for _ in 0 ..< 4 {
            if CFEqual(element, item) { return true }
            guard let parent = value(element, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            element = parent as! AXUIElement
        }
        return false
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
