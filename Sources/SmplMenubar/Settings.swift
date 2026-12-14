import Foundation

/// Switches shared by the dot's menu and Arrange. Arrange binds to the same keys with `@AppStorage`,
/// and the app follows changes from either through `UserDefaults.didChangeNotification`.
enum Settings {
    static let islandButtonKey = "islandButton"
    static let makeRoomKey = "makeRoom"

    /// Whether the island button is in the menu bar. On unless turned off.
    static var islandButton: Bool {
        get { UserDefaults.standard.object(forKey: islandButtonKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: islandButtonKey) }
    }

    /// Whether clicking the dot also makes room. Picking from the island always does.
    static var makeRoom: Bool {
        get { UserDefaults.standard.bool(forKey: makeRoomKey) }
        set { UserDefaults.standard.set(newValue, forKey: makeRoomKey) }
    }
}
