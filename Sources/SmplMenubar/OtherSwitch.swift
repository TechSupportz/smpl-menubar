import AppKit

/// System items that System Settings → Menu Bar lists with Control Center's, but whose switch is
/// somewhere else. Each was checked on macOS 27.3 by switching it in System Settings, then writing
/// the same switch directly and watching the bar:
/// - **Time Machine** is a SystemUIServer menu extra (`MenuExtra`).
/// - **Siri** is drawn by SystemUIServer. Its switch is `StatusMenuVisible` in `com.apple.Siri`, read
///   only when `com.apple.Siri.StatusMenuVisibilityChanged` is posted.
/// - **Spotlight** follows `MenuItemHidden` in `com.apple.Spotlight` (per host) at once. macOS pins
///   it beside Control Center and saves no position for it, so it can't be put left of the dot.
/// - **Text Input** follows `visible` in `com.apple.TextInputMenu` at once.
/// - **Weather** is Weather.app's menu agent. System Settings switches its login item on or off,
///   which starts or kills it, and only System Settings may do that. Launching the agent shows it
///   and quitting it hides it; launchd doesn't restart it.
///
/// System Settings also writes Siri's, Spotlight's and Weather's number in Control Center's per-host
/// preferences (2 shown, 8 not). Control Center ignores those numbers. They're kept in step here, so
/// System Settings agrees, and Weather's is how this app remembers to start the agent at login.
@MainActor
enum OtherSwitch {
    case menuExtra(MenuExtra)
    case siri, spotlight, textInput, weather

    private static let controlCenter = "com.apple.controlcenter" as CFString
    private static let weatherID = "com.apple.weather.menu"
    private static let weatherURL = URL(fileURLWithPath:
        "/System/Applications/Weather.app/Contents/Library/LoginItems/WeatherMenu.app")

    /// Who owns the item and the menus it opens.
    var ownerID: String {
        switch self {
        case .menuExtra, .siri: MenuExtra.ownerID
        case .spotlight: "com.apple.Spotlight"
        case .textInput: "com.apple.TextInputMenuAgent"
        case .weather: Self.weatherID
        }
    }

    /// Its keys in the menu bar order start with this. Nil for Spotlight, which macOS pins.
    var layoutKeyPrefix: String? {
        switch self {
        case .menuExtra(let extra): "status:\(MenuExtra.ownerID)::\(extra.bundleID)"
        case .siri: "status:\(MenuExtra.ownerID)::Siri"
        case .spotlight: nil
        case .textInput: "status:com.apple.TextInputMenuAgent::"
        case .weather: "status:\(Self.weatherID)::"
        }
    }

    var isShown: Bool {
        switch self {
        case .menuExtra(let extra): return extra.isShown
        case .siri: return Self.bool("StatusMenuVisible", "com.apple.Siri") ?? false
        // Shown unless switched off; a new Mac shows it.
        case .spotlight: return !(Self.bool("MenuItemHidden", "com.apple.Spotlight", host: true) ?? false)
        case .textInput: return Self.bool("visible", "com.apple.TextInputMenu") ?? false
        case .weather: return Self.weatherSwitchedOn
        }
    }

    /// Shows or hides the item, then reads back to confirm.
    func setShown(_ show: Bool) -> Bool {
        if isShown == show, !isWeatherOutOfStep { return true }
        switch self {
        case .menuExtra(let extra):
            return extra.setShown(show)
        case .siri:
            guard Self.set("StatusMenuVisible", show, "com.apple.Siri"),
                  Self.setControlCenterNumber("Siri", show) else { return false }
            DistributedNotificationCenter.default().postNotificationName(
                .init("com.apple.Siri.StatusMenuVisibilityChanged"), object: nil, userInfo: nil, deliverImmediately: true)
        case .spotlight:
            guard Self.set("MenuItemHidden", !show, "com.apple.Spotlight", host: true),
                  Self.setControlCenterNumber("Spotlight", show) else { return false }
        case .textInput:
            guard Self.set("visible", show, "com.apple.TextInputMenu") else { return false }
        case .weather:
            if Self.weatherSwitchedOn != show, !Self.setControlCenterNumber("Weather", show) { return false }
            guard Self.setWeatherRunning(show) else { return false }
        }
        return isShown == show
    }

    /// Starts Weather's agent if it should be in the bar and isn't running, as after a restart
    /// when this app, not System Settings, showed it.
    static func startWeatherIfNeeded() {
        if weatherSwitchedOn { setWeatherRunning(true) }
    }

    /// Weather's agent is running when it shouldn't be, or the other way round.
    private var isWeatherOutOfStep: Bool {
        guard case .weather = self else { return false }
        return Self.weatherSwitchedOn == NSRunningApplication.runningApplications(withBundleIdentifier: Self.weatherID).isEmpty
    }

    private static var weatherSwitchedOn: Bool {
        CFPreferencesSynchronize(controlCenter, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        let value = CFPreferencesCopyValue("Weather" as CFString, controlCenter, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        return ((value as? NSNumber)?.intValue ?? 0) & 0x2 != 0
    }

    /// Starts or stops Weather's agent. Starting finishes later, so it's stopped again if it was
    /// switched off meanwhile. Returns false if stopping it was refused.
    @discardableResult
    private static func setWeatherRunning(_ run: Bool) -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: weatherID)
        if run {
            guard running.isEmpty else { return true }
            // Through `open`, which carries on if this app quits first: NSWorkspace drops the
            // request when it does, so restoring Weather on quit never started it.
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-g", weatherURL.path]
            guard (try? open.run()) != nil else { return false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                MainActor.assumeIsolated {
                    guard !weatherSwitchedOn else { return }
                    NSRunningApplication.runningApplications(withBundleIdentifier: weatherID).forEach { $0.terminate() }
                }
            }
            return true
        }
        return running.allSatisfy { $0.terminate() }
    }

    private static func setControlCenterNumber(_ name: String, _ show: Bool) -> Bool {
        CFPreferencesSetValue(name as CFString, (show ? 2 : 8) as CFNumber, controlCenter, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        return CFPreferencesSynchronize(controlCenter, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }

    private static func bool(_ key: String, _ domain: String, host: Bool = false) -> Bool? {
        let hostName = host ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
        CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, hostName)
        return CFPreferencesCopyValue(key as CFString, domain as CFString, kCFPreferencesCurrentUser, hostName) as? Bool
    }

    private static func set(_ key: String, _ value: Bool, _ domain: String, host: Bool = false) -> Bool {
        let hostName = host ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
        CFPreferencesSetValue(key as CFString, value as CFBoolean, domain as CFString, kCFPreferencesCurrentUser, hostName)
        return CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, hostName)
    }
}
