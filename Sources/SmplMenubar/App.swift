import AppKit
import ServiceManagement
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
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
    private var hoverTimer: Timer?
    private var leftBarAt: Date?
    /// When the pointer arrived on the bar; hover reveals only after `revealDwell`,
    /// so passing through the bar doesn't cost a reveal and a hide.
    private var enteredBarAt: Date?
    /// Set by click-to-hide, so hover doesn't reveal again until the pointer has left the bar.
    private var hoverSuppressed = false
    /// The live activity the pointer was resting on when a reveal was due; hover waits until the
    /// pointer leaves it, so the agent is asked once per pill, not every tick.
    private var restingPill: NSRect?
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
        updateIcon()

        model.hideAgain()

        Updater.shared.isIdle = { [weak self] in
            guard let self else { return false }
            // Regular while Arrange is open, even minimized or hidden.
            return NSApp.activationPolicy() != .regular && !self.model.isShowing && NSApp.modalWindow == nil
        }
        Updater.shared.canQuit = { [model] in !model.isDragging && NSApp.modalWindow == nil }
        Updater.shared.restoreItems = { [model] in model.restoreForQuit() }
        Updater.shared.hideItems = { [model] in model.hideAgain() }
        // Picks up Full Disk Access as soon as it's granted, and apps that start later.
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.model.isDragging else { return }
                // A failed write is retried until one goes through, even if the list reads fine meanwhile.
                let retry = self.model.accessError || self.model.writePending
                if retry || self.window?.isVisible == true { self.model.refresh() }
                if retry, !self.model.accessError { self.model.apply() }
                // Once Full Disk Access is granted with Arrange open, where the banner explains it.
                if !self.model.accessError, self.window?.isVisible == true { LiveActivities.requestAccessOnce() }
            }
        }

        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickHover() }
        }

        // Opening the app yourself brings up Arrange; starting at login or after an automatic
        // update stays in the menu bar.
        let quiet = Self.launchedAsLoginItem() || CommandLine.arguments.contains(Updater.quietLaunchArgument)
        if model.accessError || !quiet {
            openArrange()
        }
        // After Arrange, so an automatic update sees whether it's open.
        Updater.shared.start()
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
        Updater.shared.discardStaged()
        // An update already gave them back, before it replaced the app.
        guard !Updater.shared.hasReplacedApp else { return }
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
        let mouse = NSEvent.mouseLocation
        if let pill = restingPill, !onBar || !pill.contains(mouse) { restingPill = nil }

        // A click reveal already includes Hidden, so there's nothing to check while it's up.
        if onBar, !model.isShowing, !hoverSuppressed, model.hasHidden, restingPill == nil {
            if let entered = enteredBarAt {
                if Date().timeIntervalSince(entered) >= Self.revealDwell {
                    enteredBarAt = nil
                    // Revealing would push the pill left, out from under a click.
                    if let pill = LiveActivities.pill(at: mouse) {
                        restingPill = pill
                    } else {
                        model.setShown(hover: true, click: model.clickShown)
                        updateIcon()
                    }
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
        if onBar || revealedMenuIsOpen() {
            leftBarAt = nil
        } else if let left = leftBarAt {
            if Date().timeIntervalSince(left) >= Self.hideDelay {
                leftBarAt = nil
                model.setShown(hover: false, click: false)
                updateIcon()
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
        if model.clickShown {
            // One write hides both sections; hover stays off until the pointer leaves the bar.
            hoverSuppressed = true
            enteredBarAt = nil
            leftBarAt = nil
            model.setShown(hover: false, click: false)
        } else {
            model.setShown(hover: model.hoverShown, click: true)
        }
        updateIcon()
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
        addSettingItems(to: menu)
        menu.addItem(.separator())
        addUpdateItem(to: menu)
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// Launch at Login and Update Automatically, shared by the dot's menu and the app menu.
    private func addSettingItems(to menu: NSMenu) {
        let login = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = LoginItem.isOn ? .on : LoginItem.needsApproval ? .mixed : .off
        let automatic = menu.addItem(withTitle: "Update Automatically", action: #selector(toggleAutomatic), keyEquivalent: "")
        automatic.target = self
        automatic.state = Updater.shared.isAutomatic ? .on : .off
    }

    /// Check for Updates, or the version waiting to install.
    private func addUpdateItem(to menu: NSMenu) {
        let updater = Updater.shared
        menu.addItem(withTitle: updater.isInstalling ? "Updating…"
                         : updater.available.map { "Update to \($0.version)…" } ?? "Check for Updates…",
                     action: updater.isInstalling ? nil : #selector(update), keyEquivalent: "").target = self
    }

    @objc private func resync() {
        model.resync()
    }

    @objc private func update() {
        if Updater.shared.available != nil {
            Updater.shared.offer()
        } else {
            Updater.shared.checkNow()
        }
    }

    @objc private func toggleAutomatic() {
        Updater.shared.isAutomatic.toggle()
    }

    @objc private func toggleLogin() {
        LoginItem.set(!(LoginItem.isOn || LoginItem.needsApproval))
    }

    @objc private func openArrange() {
        model.refresh()
        // Only from Arrange, so launching at login or after an update never shows a system prompt,
        // and before the banner's button can open Settings without the app listed there.
        if !model.accessError { LiveActivities.requestAccessOnce() }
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
            NSApp.mainMenu = mainMenu()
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

    /// The menus shown while Arrange is open. The app menu is rebuilt each time it opens, so its
    /// update item and checkmarks are current.
    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.delegate = self
        // Filled now too: shortcuts like ⌘Q only work for items that exist.
        menuNeedsUpdate(appMenu)
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = windowMenu
        NSApp.windowsMenu = windowMenu
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "smpl.menubar on GitHub", action: #selector(openGitHub), keyEquivalent: "").target = self
        main.addItem(withTitle: "Help", action: nil, keyEquivalent: "").submenu = helpMenu
        NSApp.helpMenu = helpMenu
        return main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: "About smpl.menubar", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        addUpdateItem(to: menu)
        menu.addItem(.separator())
        addSettingItems(to: menu)
        menu.addItem(withTitle: "Refresh Menu Bar", action: #selector(resync), keyEquivalent: "r").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Hide smpl.menubar", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        menu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        menu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit smpl.menubar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func openGitHub() {
        NSWorkspace.shared.open(URL(string: "https://github.com/TechSupportz/smpl-menubar")!)
    }
}
