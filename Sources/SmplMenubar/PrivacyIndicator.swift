import AppKit

/// macOS 27.3's privacy indicator: the blue pill, or white icon, shown while apps use System & App
/// Protection Override. Both come from AXVisualSupportAgent. It's entitled to
/// `com.apple.private.menubar.disable-user-hiding`, so it has no switch in System Settings and can't
/// be ⌘-dragged out of the bar. MenuBarAgent still obeys an entry for it in the app switches, which
/// `ControlCenterList` adds.
///
/// MenuBarAgent only acts on the switch going from on to off. One that starts with the switch
/// already off shows the icon anyway, so it's switched on and off again whenever either agent starts
/// (`Model.hideIndicator`).
///
/// The pill is a Live Activity, not a menu bar item, with its own setting: a number per app in
/// liveactivitiesd's `AppAuthorizationRecords`, 0 for off. With it off, the agent shows the white icon.
@MainActor
enum PrivacyIndicator {
    nonisolated static let id = "com.apple.accessibility.AXVisualSupportAgent"
    private static let domain = "com.apple.liveactivitiesd" as CFString
    private static let key = "AppAuthorizationRecords" as CFString
    private static let savedKey = "indicatorPillValue"

    static let isSupported = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0))

    static func makeApp() -> MenuApp {
        MenuApp(id: id, name: "Privacy Indicator", icon: ControlCenterModules.tile(symbol: "square.stack.3d.up.fill"))
    }

    /// Turns the pill off, keeping the setting it had; turning it back on restores that, so a pill
    /// you switched off yourself stays off. Returns whether anything changed.
    @discardableResult
    static func setPillAllowed(_ allowed: Bool) -> Bool {
        CFPreferencesAppSynchronize(domain)
        let stored = CFPreferencesCopyAppValue(key, domain)
        // Never replace a table in a shape this doesn't know.
        guard stored == nil || stored is [String: Any] else { return false }
        var records = stored as? [String: Any] ?? [:]
        let current = (records[id] as? NSNumber)?.intValue
        let defaults = UserDefaults.standard
        if allowed {
            // Nothing saved means this app didn't turn it off. -1 stands for no setting at all.
            guard let saved = defaults.object(forKey: savedKey) as? Int else { return false }
            records[id] = saved < 0 ? nil : saved
            defaults.removeObject(forKey: savedKey)
        } else {
            guard current != 0 else { return false }
            defaults.set(current ?? -1, forKey: savedKey)
            records[id] = 0
        }
        CFPreferencesSetAppValue(key, records as CFDictionary, domain)
        return CFPreferencesAppSynchronize(domain)
    }
}
