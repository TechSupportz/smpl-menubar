import Foundation

/// A classic menu extra that SystemUIServer loads, like Time Machine. System Settings lists it with
/// Control Center's items, but on macOS 27.3 its switch isn't Control Center's per-host number
/// (System Settings writes one, and Control Center ignores it). It is SystemUIServer's
/// `menuExtras` list, and writing that list does nothing until SystemUIServer restarts.
/// System Settings adds and removes the extra through HIServices' private `CoreMenuExtra` calls
/// instead; SystemUIServer then shows or hides it at once and updates `menuExtras` itself.
/// In the menu bar order it's keyed `status:com.apple.systemuiserver::<bundle ID>`.
@MainActor
struct MenuExtra {
    static let ownerID = "com.apple.systemuiserver"
    static let timeMachine = MenuExtra(
        bundleID: "com.apple.menuextra.TimeMachine",
        path: "/System/Library/CoreServices/Menu Extras/TimeMachine.menu")

    let bundleID: String
    let path: String

    private typealias GetFn = @convention(c) (CFString, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> OSStatus
    private typealias AddFn = @convention(c) (CFURL, Int32, Int32, Int32, Int32, Int32) -> OSStatus
    private typealias RemoveFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> OSStatus

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
    }

    /// The loaded extra, asked of SystemUIServer itself. Nil when it isn't in the menu bar.
    private var loaded: UnsafeMutableRawPointer? {
        guard let get = Self.function("CoreMenuExtraGetMenuExtra", as: GetFn.self) else { return nil }
        var ref: UnsafeMutableRawPointer?
        return get(bundleID as CFString, &ref) == noErr ? ref : nil
    }

    var isShown: Bool { loaded != nil }

    /// Adds or removes the extra, then asks SystemUIServer again to confirm.
    func setShown(_ show: Bool) -> Bool {
        // Without the lookup, "not loaded" can't be told from "can't ask".
        guard Self.function("CoreMenuExtraGetMenuExtra", as: GetFn.self) != nil else { return false }
        if isShown == show { return true }
        if show {
            guard let add = Self.function("CoreMenuExtraAddMenuExtra", as: AddFn.self) else { return false }
            _ = add(URL(fileURLWithPath: path) as CFURL, 0, 0, 0, 0, 0)
        } else {
            guard let remove = Self.function("CoreMenuExtraRemoveMenuExtra", as: RemoveFn.self),
                  let ref = loaded else { return false }
            _ = remove(ref, 0)
        }
        return isShown == show
    }
}
