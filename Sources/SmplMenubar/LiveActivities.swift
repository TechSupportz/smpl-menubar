import AppKit

/// Live Activities in the menu bar (a timer, Now Playing), found through MenuBarAgent's
/// accessibility tree, so hover doesn't reveal Hidden while the pointer rests on one and push it
/// out from under a click.
///
/// MenuBarAgent has one window per screen's bar. A pill is one of its children with an identifier
/// of `live-activity-pill-` and its owner's bundle ID (`com.apple.MediaRemoteUIService` for Now
/// Playing), and is shorter than the bar. They sit just left of the dot, where Hidden appears, so a
/// reveal pushes them left. Their width follows their content and the window list leaves them out,
/// so finding them takes Accessibility.
@MainActor
enum LiveActivities {
    private static let agentID = "com.apple.MenuBarAgent"
    private static let pillPrefix = "live-activity-pill-"
    private static let askedKey = "askedAccessibility"
    private static var asked = UserDefaults.standard.bool(forKey: askedKey)

    /// Asks for Accessibility once, ever: someone who later turns it off isn't asked again.
    /// Without it hover works as before.
    static func requestAccessOnce() {
        guard !asked else { return }
        asked = true
        UserDefaults.standard.set(true, forKey: askedKey)
        guard !AXIsProcessTrusted() else { return }
        // The value of kAXTrustedCheckOptionPrompt, which Swift 6 won't read from a global var.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// The pill under the pointer, spanning its bar's full height so the gap above and below it
    /// counts too, in AppKit screen coordinates. Nil without Accessibility.
    static func pill(at mouse: NSPoint) -> NSRect? {
        guard AXIsProcessTrusted(),
              let pid = NSRunningApplication.runningApplications(withBundleIdentifier: agentID).first?.processIdentifier
        else { return nil }
        let agent = AXUIElementCreateApplication(pid)
        // Each call can wait out its timeout, so a hung agent gets one budget for the whole search.
        let deadline = Date().addingTimeInterval(0.15)
        // Accessibility measures from the top left of the main screen; AppKit from the bottom left.
        let mainTop = NSScreen.screens.first?.frame.maxY ?? 0
        for bar in children(of: agent) where string(bar, kAXRoleAttribute) == kAXWindowRole {
            guard let barFrame = frame(of: bar) else { continue }
            // Only the bar under the pointer, so other screens' items aren't asked about.
            let barRect = NSRect(x: barFrame.minX, y: mainTop - barFrame.maxY, width: barFrame.width, height: barFrame.height)
            guard barRect.insetBy(dx: -4, dy: 0).contains(mouse) else { continue }
            for item in children(of: bar) {
                guard Date() < deadline else { return nil }
                guard string(item, kAXIdentifierAttribute)?.hasPrefix(pillPrefix) == true,
                      let pill = frame(of: item), !pill.isEmpty else { continue }
                let rect = NSRect(x: pill.minX - 4, y: mainTop - barFrame.maxY, width: pill.width + 8, height: barFrame.height)
                if rect.contains(mouse) { return rect }
            }
        }
        return nil
    }

    /// A timeout only covers the element it's set on, so each one gets its own: a busy agent
    /// mustn't stall the hover timer.
    private static func bounded(_ element: AXUIElement) -> AXUIElement {
        AXUIElementSetMessagingTimeout(element, 0.1)
        return element
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: AnyObject?
        AXUIElementCopyAttributeValue(bounded(element), kAXChildrenAttribute as CFString, &value)
        return value as? [AXUIElement] ?? []
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        AXUIElementCopyAttributeValue(bounded(element), attribute as CFString, &value)
        return value as? String
    }

    /// In accessibility coordinates.
    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: AnyObject?, size: AnyObject?
        let element = bounded(element)
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }
}
