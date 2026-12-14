import AppKit
import ServiceManagement
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private let model = Model()
    private var statusItem: NSStatusItem!
    /// Thin line between Hidden and Buried, shown only while Buried is and Hidden has items.
    private var divider: NSStatusItem!
    private var window: NSWindow?
    /// Opens the island; right of the dot. Turned off from the menu with Island Button.
    private var islandItem: NSStatusItem!
    private let island = Island()
    /// Keeps a reveal up while the island waits for a picked item to appear and opens it.
    private var holdRevealUntil: Date?
    /// A menu opened from the island, watched so everything hides again as soon as it closes.
    private var pickedMenu: PickedMenu?
    /// When the watched menu was first seen closed; a brief gap while it redraws doesn't count.
    private var pickedMenuClosedAt: Date?
    /// The app that was in front when this app emptied the menu bar for room; it comes back after.
    private var appBeforeRoom: NSRunningApplication?
    private var roomIsOpen = false
    private var hoverTimer: Timer?
    private var leftBarAt: Date?
    /// When the pointer arrived on the bar; hover reveals only after `revealDwell`,
    /// so passing through the bar doesn't cost a reveal and a hide.
    private var enteredBarAt: Date?
    /// Set by click-to-hide, so hover doesn't reveal again until the pointer has left the bar.
    private var hoverSuppressed = false
    private static let revealDwell: TimeInterval = 0.25
    /// How long revealed items stay after the pointer leaves the bar; set in Arrange.
    private static var hideDelay: TimeInterval {
        let value = UserDefaults.standard.double(forKey: HideDelay.key)
        return value > 0 ? value : HideDelay.default
    }

    func applicationDidFinishLaunching(_: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(clicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        divider = NSStatusBar.system.statusItem(withLength: 9)
        divider.autosaveName = Model.dividerName
        divider.button?.image = Self.dividerImage()
        divider.isVisible = false
        islandItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        islandItem.autosaveName = Model.islandName
        islandItem.button?.image = Self.islandImage()
        islandItem.button?.setAccessibilityLabel("Show Island")
        islandItem.button?.toolTip = "Show hidden items in an island"
        islandItem.button?.target = self
        islandItem.button?.action = #selector(islandClicked)
        islandItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        islandItem.isVisible = Settings.islandButton
        updateIcon()

        model.apply()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.placeIslandButton() }

        // The island button setting can change from the dot's menu or from Arrange.
        islandButtonOn = Settings.islandButton
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyIslandButtonSetting() }
        }
        // Someone else coming to the front ends the room; their menus are back anyway.
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeRoom(reactivate: false) }
        }

        // Picks up Full Disk Access as soon as it's granted, and apps that start later.
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.model.isDragging else { return }
                // A failed write is retried until one goes through, even if the list reads fine meanwhile.
                let retry = self.model.accessError || self.model.writePending
                if retry || self.window?.isVisible == true { self.model.refresh() }
                if retry, !self.model.accessError { self.model.apply() }
            }
        }

        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickHover() }
        }

        // Opening the app yourself brings up Arrange; starting at login stays in the menu bar.
        if model.accessError || !Self.launchedAsLoginItem() {
            openArrange()
        }
    }

    private static func launchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// Opening the app again (Finder, Spotlight, Raycast) brings up Arrange.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        openArrange()
        return false
    }

    /// Quitting gives back every app this app switched off; the next launch hides them again.
    func applicationWillTerminate(_: Notification) {
        hoverTimer?.invalidate()
        island.close()
        model.restoreForQuit()
    }

    // MARK: Hover → Hidden section

    /// Resting on the menu bar reveals Hidden. Whatever's revealed, by hover or click, goes
    /// `hideDelay` after the pointer leaves the bar and no menu from a revealed item is open.
    private func tickHover() {
        let onBar = Self.pointerIsOnMenuBar(revealed: model.isShowing)
        if !onBar {
            hoverSuppressed = false
            enteredBarAt = nil
        }

        // A click reveal already includes Hidden, so there's nothing to check while it's up.
        if onBar, !model.isShowing, !hoverSuppressed, model.hasHidden {
            if let entered = enteredBarAt {
                if Date().timeIntervalSince(entered) >= Self.revealDwell {
                    enteredBarAt = nil
                    model.setShown(hover: true, click: model.clickShown)
                    updateIcon()
                }
            } else {
                enteredBarAt = Date()
            }
        } else {
            // The dwell only counts while a reveal could happen the whole time.
            enteredBarAt = nil
        }
        guard model.isShowing else {
            leftBarAt = nil
            return
        }
        if let watched = pickedMenu {
            if revealedMenuIsOpen() {
                pickedMenu = .open
                pickedMenuClosedAt = nil
            } else if case .open = watched {
                // Closing the menu is the last click it takes: no second click on the dot.
                let closedAt = pickedMenuClosedAt ?? Date()
                pickedMenuClosedAt = closedAt
                if Date().timeIntervalSince(closedAt) >= 0.3 { return hideAll() }
            } else if case let .pressed(at) = watched, Date().timeIntervalSince(at) > 2 {
                // It never opened; leave the reveal to the usual rules.
                pickedMenu = nil
            }
        }
        let holding = holdRevealUntil.map { Date() < $0 } ?? false
        if onBar || holding || revealedMenuIsOpen() {
            leftBarAt = nil
        } else if let left = leftBarAt {
            if Date().timeIntervalSince(left) >= Self.hideDelay {
                leftBarAt = nil
                hideAll()
            }
        } else {
            leftBarAt = Date()
        }
    }

    /// Whether a revealed app has a menu, popover or panel open: one of its windows above normal
    /// level hanging from the menu bar, apart from its menu bar items themselves. Floating panels
    /// elsewhere on screen don't count, so they can't hold a reveal open.
    private func revealedMenuIsOpen() -> Bool {
        let owners = model.revealedOwners
        guard !owners.isEmpty else { return false }
        let pids = Set(NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier.map(owners.contains) ?? false }
            .map(\.processIdentifier))
        guard !pids.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
              as? [[String: Any]] else { return false }
        // Each screen's bar in window-list coordinates (origin at the top left of the main screen).
        let mainTop = NSScreen.screens.first?.frame.maxY ?? 0
        let bars = NSScreen.screens.map { screen in
            let height = max(screen.frame.maxY - screen.visibleFrame.maxY, screen.safeAreaInsets.top, NSStatusBar.system.thickness)
            return CGRect(x: screen.frame.minX, y: mainTop - screen.frame.maxY, width: screen.frame.width, height: height)
        }
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        return windows.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let layer = window[kCGWindowLayer as String] as? Int, layer > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds)
            else { return false }
            return bars.contains { bar in
                // Its top edge is at or just below the bar (a popover's arrow leaves a gap), and it
                // reaches down past the bar. The top can sit above the screen: Dropover's popover
                // starts 35 pt above it. Overlap, not midpoint: a menu can straddle two displays.
                guard rect.maxX > bar.minX, rect.minX < bar.maxX,
                      rect.minY <= bar.maxY + 16, rect.maxY > bar.maxY else { return false }
                // A menu bar item itself: status level and no taller than the bar.
                return !(layer == statusLevel && rect.height <= bar.height + 2)
            }
        }
    }

    /// Uses each screen's real bar height (taller than `NSStatusBar.thickness` beside a notch).
    /// Where the bar is hidden (full screen), only the top edge that brings it down reveals;
    /// once revealed, the usual bar strip keeps it shown.
    private static func pointerIsOnMenuBar(revealed: Bool) -> Bool {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.contains { screen in
            guard screen.frame.contains(mouse) else { return false }
            let bar = max(screen.frame.maxY - screen.visibleFrame.maxY, screen.safeAreaInsets.top)
            let height = bar > 0 ? bar : (revealed ? NSStatusBar.system.thickness + 2 : 2)
            return mouse.y >= screen.frame.maxY - height
        }
    }

    // MARK: Click → everything

    @objc private func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            showMenu()
            return
        }
        island.close()
        if model.clickShown {
            // One write hides both sections; hover stays off until the pointer leaves the bar.
            hoverSuppressed = true
            enteredBarAt = nil
            leftBarAt = nil
            hideAll()
            return
        }
        model.setShown(hover: model.hoverShown, click: true)
        if Settings.makeRoom { openRoom() }
        updateIcon()
    }

    /// Hides everything revealed and gives the bar back to the app that was in front.
    private func hideAll() {
        MenuBarItems.cancel()
        pickedMenu = nil
        pickedMenuClosedAt = nil
        holdRevealUntil = nil
        model.setShown(hover: false, click: false)
        closeRoom(reactivate: true)
        updateIcon()
    }

    // MARK: Island

    @objc private func islandClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            showMenu()
            return
        }
        if island.isOpen { return island.close() }
        model.refresh()
        let screen = islandItem.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        island.show(model.islandApps, on: screen) { [weak self] id in self?.pick(id) }
    }

    /// Opens a picked app's menu bar item: reveals Hidden and Buried, makes room so the item isn't
    /// under the front app's menus, then presses it once it's on screen. Without Accessibility the
    /// items are left revealed to click by hand.
    private func pick(_ id: String) {
        let ticket = MenuBarItems.reserve()
        holdRevealUntil = Date().addingTimeInterval(4)
        if !model.clickShown { model.setShown(hover: model.hoverShown, click: true) }
        updateIcon()
        openRoom()
        guard MenuBarItems.isTrusted(prompt: true) else {
            holdRevealUntil = nil
            return
        }
        let module = ControlCenterModules.isModule(id) ? id : nil
        // A moment for the bar to spread out into the room before looking for the item.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            // Hiding everything or picking again in the meantime calls this press off.
            guard let self, MenuBarItems.isCurrent(ticket) else { return }
            MenuBarItems.press(ticket: ticket, app: id, owners: self.model.itemOwnerIDs(id), module: module, timeout: 3) { [weak self] pressed in
                // From here an open menu keeps the reveal up, as with any other click.
                self?.holdRevealUntil = nil
                if pressed {
                    self?.pickedMenu = .pressed(at: Date())
                    self?.pickedMenuClosedAt = nil
                }
            }
        }
    }

    // MARK: Room

    /// Arrange on screen or minimized to the Dock; either way it needs the app to stay regular.
    private var arrangeIsOpen: Bool {
        guard let window else { return false }
        return window.isVisible || window.isMiniaturized
    }

    /// Brings this app to the front with no menus, so the bar has no app menus in it and every item
    /// fits; Barbee does the same with its ShowAllMenuBarItems agent. Only a regular app owns the
    /// menu bar's menus, so a Dock icon shows meanwhile. Skipped while Arrange is open: its menus
    /// are short and it already has the bar.
    private func openRoom() {
        guard !roomIsOpen, !arrangeIsOpen else { return }
        let front = NSWorkspace.shared.frontmostApplication
        appBeforeRoom = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        roomIsOpen = true
        NSApp.mainMenu = NSMenu()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    /// Back to a menu bar app. With `reactivate`, the app that was in front comes back, so its
    /// menus return; not when someone else already took the front.
    private func closeRoom(reactivate: Bool) {
        guard roomIsOpen else { return }
        roomIsOpen = false
        if arrangeIsOpen {
            NSApp.mainMenu = Self.mainMenu()
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
        if reactivate, NSApp.isActive { appBeforeRoom?.activate() }
        appBeforeRoom = nil
    }

    private func updateIcon() {
        statusItem.button?.image = Self.dot(filled: !model.isShowing)
        // It separates Hidden from Buried, so with no Hidden items it would just sit beside the dot.
        divider.isVisible = model.clickShown && model.hasHidden
    }

    private static func dividerImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 9, height: 18), flipped: false) { rect in
            NSColor.black.withAlphaComponent(0.5).set()
            NSBezierPath(roundedRect: NSRect(x: rect.midX - 0.5, y: rect.midY - 6, width: 1, height: 12),
                         xRadius: 0.5, yRadius: 0.5).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    /// A small outlined capsule, drawn like the dot.
    private static func islandImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let capsule = NSRect(x: rect.midX - 6.5, y: rect.midY - 3.25, width: 13, height: 6.5)
            NSColor.black.set()
            let path = NSBezierPath(roundedRect: capsule, xRadius: 3.25, yRadius: 3.25)
            path.lineWidth = 1.5
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func dot(filled: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let d: CGFloat = 8
            let circle = NSRect(x: rect.midX - d / 2, y: rect.midY - d / 2, width: d, height: d)
            NSColor.black.set()
            if filled {
                NSBezierPath(ovalIn: circle).fill()
            } else {
                let path = NSBezierPath(ovalIn: circle.insetBy(dx: 0.75, dy: 0.75))
                path.lineWidth = 1.5
                path.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: Menu & window

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Arrange…", action: #selector(openArrange), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Refresh Menu Bar", action: #selector(resync), keyEquivalent: "r").target = self
        let login = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = LoginItem.isOn ? .on : LoginItem.needsApproval ? .mixed : .off
        let islandButton = menu.addItem(withTitle: "Island Button", action: #selector(toggleIslandButton), keyEquivalent: "")
        islandButton.target = self
        islandButton.state = Settings.islandButton ? .on : .off
        let room = menu.addItem(withTitle: "Make Room When Revealing", action: #selector(toggleMakeRoom), keyEquivalent: "")
        room.target = self
        room.state = Settings.makeRoom ? .on : .off
        room.toolTip = "Clicking the dot also clears the app menus from the bar, so every item fits"
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        // Shown from whichever of our items was clicked.
        let item: NSStatusItem = NSApp.currentEvent?.window == islandItem.button?.window ? islandItem : statusItem
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func toggleIslandButton() {
        Settings.islandButton.toggle()
    }

    /// Shows or hides the island button to match its setting, which the dot's menu and Arrange both change.
    /// Compared with the setting, not with `isVisible`, which flickers off while the button is placed.
    private var islandButtonOn = true

    private func applyIslandButtonSetting() {
        let on = Settings.islandButton
        guard islandButtonOn != on else { return }
        islandButtonOn = on
        islandItem.isVisible = on
        if on {
            // A moment for MenuBarAgent to record it before it's moved beside the dot.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.placeIslandButton() }
        } else {
            island.close()
        }
    }

    /// Moves the island button beside the dot. MenuBarAgent records a new item's place a moment
    /// after it appears, and an item only moves to its saved place by reappearing: so the button's
    /// place is written, then it's hidden and shown again.
    private func placeIslandButton() {
        guard islandItem.isVisible else { return }
        model.placeIslandButton()
        islandItem.isVisible = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.islandItem.isVisible = self.islandButtonOn
        }
    }

    @objc private func toggleMakeRoom() {
        Settings.makeRoom.toggle()
    }

    @objc private func resync() {
        model.resync()
    }

    @objc private func toggleLogin() {
        LoginItem.set(!(LoginItem.isOn || LoginItem.needsApproval))
    }

    @objc private func openArrange() {
        // Arrange gets its own menus, and the app from before the room shouldn't jump over it later.
        closeRoom(reactivate: false)
        model.refresh()
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ArrangeView(model: model)))
            window.title = "smpl.menubar"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            // Window dragging lives in ArrangeView via WindowDragGesture so AppKit never hijacks row drags.
            window.isMovableByWindowBackground = false
            window.setContentSize(NSSize(width: 980, height: 540))
            window.isReleasedWhenClosed = false
            // Like System Settings: no full screen; the green button makes the window full height.
            window.collectionBehavior.insert(.fullScreenNone)
            window.center()
            window.delegate = self
            self.window = window
        }
        // A Dock icon and app menu while Arrange is open, like a regular app.
        if NSApp.activationPolicy() != .regular {
            NSApp.mainMenu = Self.mainMenu()
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Zoom keeps the width and fills the screen's height, as System Settings does.
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        guard let screen = window.screen?.visibleFrame else { return newFrame }
        return NSRect(x: window.frame.minX, y: screen.minY, width: window.frame.width, height: screen.height)
    }

    /// Closing Arrange takes the app back to the menu bar only.
    func windowWillClose(_: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    private static func mainMenu() -> NSMenu {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit smpl.menubar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = windowMenu
        NSApp.windowsMenu = windowMenu
        return main
    }
}

/// Where a menu opened from the island is: pressed and not yet seen, or seen open.
private enum PickedMenu {
    case pressed(at: Date)
    case open
}
