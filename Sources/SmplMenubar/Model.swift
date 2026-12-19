import AppKit
import Observation

/// Listed from most to least visible. In the menu bar: Buried, Hidden, the dot, then Visible.
enum Section: String, CaseIterable, Identifiable {
    // Buried keeps its old stored name so saved arrangements carry over.
    case visible, hidden, buried = "alwaysHidden", disabled
    var id: String { rawValue }
    var title: String {
        switch self {
        case .visible: "Visible"
        case .hidden: "Hidden"
        case .buried: "Buried"
        case .disabled: "Disabled"
        }
    }
    var subtitle: String {
        switch self {
        case .visible: "Always in the menu bar"
        case .hidden: "Shows when you hover the bar"
        case .buried: "Shows when you click the dot"
        case .disabled: "Never shown"
        }
    }
    var symbol: String {
        switch self {
        case .visible: "eye"
        case .hidden: "cursorarrow.rays"
        case .buried: "eye.slash"
        case .disabled: "nosign"
        }
    }
}

struct MenuApp: Identifiable, Hashable {
    let id: String // bundle ID
    let name: String
    let icon: NSImage
}

@MainActor
@Observable
final class Model {
    private(set) var apps: [MenuApp] = []
    /// System items not in Arrange because they're switched off in System Settings.
    private(set) var addableModules: [MenuApp] = []
    /// Apps switched off in System Settings, not by this app. They show under Disabled
    /// and are left alone until dragged somewhere else.
    private var offElsewhere: Set<String> = []
    private(set) var accessError = false
    /// Accessibility lets hover skip Live Activities (`LiveActivities`); everything else works without it.
    private(set) var hasAccessibility = AXIsProcessTrusted()
    /// A switch write failed and the state it wanted isn't on screen yet. Only a successful
    /// write clears it; reading the list fine (which clears `accessError`) doesn't.
    private(set) var writePending = false
    /// Set while Arrange is mid-drag so background refreshes don't mutate the list under the pointer.
    @ObservationIgnored var isDragging = false {
        didSet {
            if !isDragging, needsRefreshAfterDrag {
                needsRefreshAfterDrag = false
                refresh()
            }
        }
    }
    @ObservationIgnored private var needsRefreshAfterDrag = false

    /// Hidden section revealed by hovering the menu bar.
    private(set) var hoverShown = false
    /// Everything revealed by clicking the dot.
    private(set) var clickShown = false
    var isShowing: Bool { hoverShown || clickShown }
    /// Whether hovering has anything to reveal: a Hidden app whose menu bar item is running.
    /// Without one, the dot stays put on hover.
    var hasHidden: Bool {
        let hidden = sections.keys.filter { $0 != ownID && section(of: $0) == .hidden }
        guard !hidden.isEmpty else { return false }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return hidden.contains {
            ControlCenterModules.isModule($0) || !(itemOwners[$0] ?? [$0]).isDisjoint(with: running)
        }
    }

    /// Bundle IDs owning the items on screen only because of a reveal (Hidden on hover or click, Buried on click).
    var revealedOwners: Set<String> {
        var owners = Set<String>()
        for id in sections.keys where id != ownID {
            let section = section(of: id)
            if section == .hidden && isShowing || section == .buried && clickShown {
                // A module's menus belong to Control Center, or to whatever else draws it.
                owners.formUnion(ControlCenterModules.isModule(id) ? [ControlCenterModules.menuOwner(of: id)] : itemOwners[id] ?? [id])
            }
        }
        return owners
    }

    /// Sets both flags together and writes the switches at most once, and only when
    /// what's on screen changes: every write makes macOS rebuild the affected items.
    func setShown(hover: Bool, click: Bool) {
        let wasShowing = isShowing, wasClick = clickShown
        hoverShown = hover
        clickShown = click
        if isShowing != wasShowing || clickShown != wasClick { apply() }
    }

    private var sections: [String: Section] {
        didSet { Defaults.sections = sections.mapValues(\.rawValue) }
    }
    /// The order you arranged apps in, across all sections; apps not in it follow, by name.
    private var order: [String] {
        didSet { Defaults.order = order }
    }
    /// Apps this app switched off, and only those. Moving one back to Visible, or quitting,
    /// switches it on again (except Disabled ones); apps you switched off yourself in
    /// System Settings are never touched.
    private var managed: Set<String> {
        didSet { Defaults.managed = managed }
    }

    private let ownID = Bundle.main.bundleIdentifier ?? ""
    static let dividerName = "Divider"
    /// App bundle ID → bundle IDs that own its menu bar items.
    private var itemOwners: [String: Set<String>] = [:]
    /// The switches from the last confirmed write.
    private var lastWritten: [String: Bool]?
    @ObservationIgnored private var agentWatch: NSKeyValueObservation?
    @ObservationIgnored private var unlockWatch: [NSObjectProtocol] = []
    @ObservationIgnored private var agentPIDs: Set<pid_t> = []
    @ObservationIgnored private var pendingIndicatorHide: DispatchWorkItem?

    init() {
        sections = Defaults.sections.compactMapValues(Section.init(rawValue:))
        managed = Defaults.managed
        order = Defaults.order
        migrateDisabled()
        // Only when it belongs in Visible: one meant to be hidden could finish starting after
        // the first write hides it, and stay in the bar.
        if (sections[ControlCenterModules.prefix + "Weather"] ?? .visible) == .visible {
            OtherSwitch.startWeatherIfNeeded()
        }
        refresh()
        watchAgents()
    }

    /// The privacy indicator can't be revealed and hidden like an app, and macOS pins Spotlight in
    /// place, so they're only ever Visible or Disabled (for Spotlight, taken out of the menu bar).
    static func canMove(_ id: String, to section: Section) -> Bool {
        (id != PrivacyIndicator.id && !ControlCenterModules.isPinned(id)) || section == .visible || section == .disabled
    }

    /// Why an item that `canMove` limits can't go everywhere, for Arrange.
    static func placementHint(_ id: String) -> String {
        ControlCenterModules.isPinned(id) ? "macOS keeps it beside Control Center" : "Only Visible or Disabled"
    }

    /// Hides everything that should be hidden, at launch or after `restoreForQuit` when the app stays open.
    func hideAgain() {
        apply()
        hideIndicator(after: 1.5)
    }

    /// Switches the privacy indicator on, then off, which is what makes macOS drop it. Turning the
    /// pill off brings up the white icon, so that goes first and gets a moment.
    private func hideIndicator(after delay: TimeInterval) {
        pendingIndicatorHide?.cancel()
        guard PrivacyIndicator.isSupported, sections[PrivacyIndicator.id] == .disabled else { return }
        // Ours before either write, so moving it back or quitting puts the pill back too.
        if !managed.contains(PrivacyIndicator.id) { managed.insert(PrivacyIndicator.id) }
        let pillChanged = PrivacyIndicator.setPillAllowed(false)
        // The switches may still match the last write, but the pill doesn't: moving it back must write.
        if pillChanged { lastWritten = nil }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sections[PrivacyIndicator.id] == .disabled else { return }
            // Nothing on screen to drop: just make sure the switch is off. Starting the agent
            // brings us back here (`watchAgents`).
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: PrivacyIndicator.id).isEmpty else {
                return self.apply()
            }
            // The switch has to really go on and off again; if it didn't go on, try the whole thing later.
            if !self.cycle([PrivacyIndicator.id: true]) { self.hideIndicator(after: 3) }
        }
        pendingIndicatorHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (pillChanged ? max(delay, 1.5) : delay), execute: work)
    }

    /// Hides the privacy indicator again when MenuBarAgent or the agent that draws it restarts.
    /// Workspace launch notifications skip background apps like these; `runningApplications` doesn't.
    private func watchAgents() {
        guard PrivacyIndicator.isSupported else { return }
        agentPIDs = Self.currentAgentPIDs()
        agentWatch = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // The lookup can come back empty for a moment while another app quits, so
                    // every process ID seen is remembered: only a new one is a restart.
                    let now = Self.currentAgentPIDs()
                    let restarted = !now.isSubset(of: self.agentPIDs)
                    self.agentPIDs.formUnion(now)
                    if restarted { self.hideIndicator(after: 1.5) }
                }
            }
        }
        // Locking the screen or sleeping brings the indicator back without restarting either agent.
        let hide: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.hideIndicator(after: 2) }
        }
        unlockWatch = [
            DistributedNotificationCenter.default().addObserver(
                forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main, using: hide),
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main, using: hide),
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main, using: hide),
        ]
    }

    private static func currentAgentPIDs() -> Set<pid_t> {
        Set([menuBarAgentID, PrivacyIndicator.id]
            .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .map(\.processIdentifier))
    }

    /// The first version filed apps already switched off in System Settings under Always Hidden
    /// (now Buried), so they came back on every click. The backup taken before that first run
    /// says which they were; they move to Disabled, once.
    private func migrateDisabled() {
        guard !UserDefaults.standard.bool(forKey: "migratedDisabled") else { return }
        // No backup yet means a fresh install: nothing to move. An unreadable one is retried next launch.
        if FileManager.default.fileExists(atPath: Self.backupURL.path) {
            guard let off = ControlCenterList.switchedOff(inBackup: Self.backupURL) else { return }
            for id in off where sections[id] == .buried { sections[id] = .disabled }
        }
        UserDefaults.standard.set(true, forKey: "migratedDisabled")
    }

    private static var backupURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "smpl-menubar/controlcenter-backup.plist")
    }

    func section(of app: MenuApp) -> Section { section(of: app.id) }

    private func section(of id: String) -> Section {
        offElsewhere.contains(id) ? .disabled : sections[id] ?? .visible
    }

    func apps(in section: Section) -> [MenuApp] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let listed = apps.enumerated()
            .filter { self.section(of: $0.element) == section }
            .sorted { (rank[$0.element.id] ?? .max, $0.offset) < (rank[$1.element.id] ?? .max, $1.offset) }
            .map(\.element)
        // The privacy indicator heads Disabled, where it's easy to find and drag back.
        guard section == .disabled, let i = listed.firstIndex(where: { $0.id == PrivacyIndicator.id }) else { return listed }
        return [listed[i]] + listed.enumerated().filter { $0.offset != i }.map(\.element)
    }

    /// Moves an app into a section, placed before `target` (an app in that section) or at its end.
    func move(_ id: String, to section: Section, before target: String? = nil) {
        // Only rows listed here; drops can also carry plain text from other apps.
        guard id != target, Self.canMove(id, to: section), apps.contains(where: { $0.id == id }) else { return }
        // A system item has no use in Disabled: it's simply taken out of the menu bar.
        if section == .disabled, ControlCenterModules.isModule(id) { return removeModule(id) }
        let oldSection = self.section(of: id)
        // macOS keeps Spotlight beside Control Center whatever the order says.
        if oldSection == section, ControlCenterModules.isPinned(id) { return }
        // Dragging an app switched off elsewhere out of Disabled hands it to this app.
        let adopting = offElsewhere.contains(id) && section != .disabled
        if adopting {
            managed.insert(id)
            offElsewhere.remove(id)
        }
        let oldOrder = apps(in: section).map(\.id)

        var full = Section.allCases.flatMap { apps(in: $0).map(\.id) }
        full = (order.filter { !full.contains($0) } + full).filter { $0 != id }
        if let target, let i = full.firstIndex(of: target) {
            full.insert(id, at: i)
        } else if let last = full.lastIndex(where: { self.section(of: $0) == section }) {
            full.insert(id, at: last + 1)
        } else {
            full.append(id)
        }
        order = full
        if adopting || oldSection != section { sections[id] = section }
        let reordered = apps(in: section).map(\.id) != oldOrder
        guard adopting || oldSection != section || reordered else { return }

        // The window updates now; the system writes wait a turn, so the drop returns
        // at once and macOS lets go of the drag image instead of holding it on screen.
        let reseat = oldSection == section && reordered
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // A reorder leaves every switch as it was. Reseating first keeps apply() from placing
            // the items itself and hiding which ones moved.
            if reseat {
                self.reseat(section)
            } else if id == PrivacyIndicator.id, section == .disabled {
                self.hideIndicator(after: 0)
            } else {
                self.apply()
            }
            if self.isDragging {
                self.needsRefreshAfterDrag = true
            } else {
                self.refresh()
            }
        }
    }

    /// Switches on a system item that's off in System Settings and lists it at the end of Visible.
    /// It counts as ours until the write confirms, so a failed write is retried.
    func addModule(_ id: String) {
        guard ControlCenterModules.isModule(id) else { return }
        managed.insert(id)
        // The full order as Arrange shows it, so the new row and its menu bar slot agree.
        let shown = Section.allCases.flatMap { apps(in: $0).map(\.id) }
        order = (order.filter { !shown.contains($0) } + shown).filter { $0 != id } + [id]
        sections[id] = .visible
        lastWritten = nil
        // Listed first, so the layout ranks it where its row is.
        refresh()
        apply()
        refresh()
    }

    /// Switches a system item off, as System Settings' "Don't Show" does, and takes it out of
    /// Arrange; it goes back to the Add System Item menu.
    func removeModule(_ id: String) {
        guard ControlCenterModules.isModule(id), apps.contains(where: { $0.id == id }) else { return }
        guard ControlCenterModules.setShown([id: false]) else {
            accessError = true
            return
        }
        sections.removeValue(forKey: id)
        managed.remove(id)
        order.removeAll { $0 == id }
        lastWritten = nil
        refresh()
    }

    /// Owner bundle ID → the app's place in its section, for the menu bar layout.
    private func ownerRanks(_ section: Section) -> [String: Int] {
        var ranks: [String: Int] = [:]
        let ids = apps(in: section).map(\.id)
        // Apps not running right now keep their place after the listed ones.
        let rest = sections.filter { $0.value == section && !ids.contains($0.key) }.keys.sorted()
        for (i, id) in (ids + rest).enumerated() {
            for owner in itemOwners[id] ?? [id] where ranks[owner] == nil { ranks[owner] = i }
        }
        return ranks
    }

    /// Items only take a new place when they reappear, so after a reorder the apps that moved and
    /// are on screen now are switched off, then put back as their sections call for. They count
    /// as ours meanwhile, so quitting restores them. Hidden and Buried items that are hidden
    /// right now need nothing: every reveal places them in order.
    private func reseat(_ section: Section) {
        let moved: Set<String>
        switch section {
        case .visible:
            moved = MenuBarLayout.reorderRightOfDot(ownID: ownID, dividerName: Self.dividerName, ranks: ownerRanks(.visible))
        case .hidden where isShowing, .buried where clickShown:
            moved = placeLeftOfDot()
        default:
            return
        }
        let ids = apps(in: section).map(\.id).filter { !(itemOwners[$0] ?? [$0]).isDisjoint(with: moved) }
        cycle(ids)
    }

    /// Rebuilds the whole menu bar from Arrange: every listed app's switch is flipped to the
    /// opposite of what its section calls for, then set right a moment later, in order. Every
    /// switch really changes, so macOS redraws each item, even one stuck on screen while its saved
    /// switch already says off. Hidden, Buried and Disabled apps flash briefly as a result.
    /// Apps switched off in System Settings aren't touched.
    ///
    /// First restarts MenuBarAgent: after running a while it can stop acting on switch changes,
    /// leaving items off screen though their switches say on. The rebuild waits for the new
    /// agent, which re-reads the switches and positions as it starts and could undo it otherwise.
    func resync() {
        let agents = NSRunningApplication.runningApplications(withBundleIdentifier: Self.menuBarAgentID)
        guard !agents.isEmpty else { return rebuild() }
        let old = Set(agents.map(\.processIdentifier))
        for pid in old { kill(pid, SIGTERM) }
        waitForMenuBarAgent(replacing: old, tries: 25)
    }

    private static let menuBarAgentID = "com.apple.MenuBarAgent"

    /// Polls until launchd has started a new MenuBarAgent, gives it a moment to settle, then
    /// rebuilds. Rebuilds anyway after about 5 seconds.
    private func waitForMenuBarAgent(replacing old: Set<pid_t>, tries: Int) {
        let restarted = NSRunningApplication.runningApplications(withBundleIdentifier: Self.menuBarAgentID)
            .contains { !old.contains($0.processIdentifier) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (restarted ? 0.6 : 0.2)) { [weak self] in
            guard let self else { return }
            if restarted || tries <= 0 {
                self.rebuild()
            } else {
                self.waitForMenuBarAgent(replacing: old, tries: tries - 1)
            }
        }
    }

    private func rebuild() {
        refresh()
        guard !accessError else { return }
        _ = MenuBarLayout.reorderRightOfDot(ownID: ownID, dividerName: Self.dividerName, ranks: ownerRanks(.visible))
        placeLeftOfDot()
        let target = desiredSwitches()
        let flipped = Dictionary(uniqueKeysWithValues: apps.map(\.id)
            .filter { !offElsewhere.contains($0) }
            .map { ($0, !(target[$0] ?? true)) })
        if flipped.isEmpty {
            lastWritten = nil
            apply()
        } else {
            // This switches the privacy indicator too, so the restart needn't.
            pendingIndicatorHide?.cancel()
            cycle(flipped)
        }
    }

    /// Switches `ids` off, then a moment later writes every switch from the state as it is then.
    @discardableResult
    private func cycle(_ ids: [String]) -> Bool {
        cycle(Dictionary(uniqueKeysWithValues: ids.map { ($0, false) }))
    }

    /// Writes `changes`, then a moment later writes every switch from the state as it is then.
    /// Returns whether the first write was confirmed.
    @discardableResult
    private func cycle(_ changes: [String: Bool]) -> Bool {
        guard !changes.isEmpty else { return true }
        // Apps switched off count as ours meanwhile, so quitting restores them.
        managed.formUnion(changes.filter { !$0.value }.keys)
        lastWritten = nil
        let ok = Self.setSwitches(changes)
        if !ok {
            accessError = true
            writePending = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            // Positions again, in case MenuBarAgent rewrote them as the items went; Hidden and
            // Buried are placed by write(). Every switch comes from the state as it is now, so an
            // app moved in the meantime lands in its new section, and a failed write is retried.
            _ = MenuBarLayout.reorderRightOfDot(ownID: self.ownID, dividerName: Self.dividerName, ranks: self.ownerRanks(.visible))
            self.lastWritten = nil
            self.apply()
        }
        return ok
    }

    @discardableResult
    private func placeLeftOfDot() -> Set<String> {
        MenuBarLayout.place(ownID: ownID, dividerName: Self.dividerName,
                            hiddenRanks: ownerRanks(.hidden), buriedRanks: ownerRanks(.buried))
    }

    /// Re-reads the list and shows the apps that currently have menu bar items.
    func refresh() {
        let trusted = AXIsProcessTrusted()
        if hasAccessibility != trusted { hasAccessibility = trusted }
        guard let entries = ControlCenterList.read() else {
            accessError = true
            return
        }
        if accessError { accessError = false }
        itemOwners = Dictionary(entries.map { ($0.bundleID, Set($0.itemBundleIDs + [$0.bundleID])) },
                                uniquingKeysWith: { $0.union($1) })
        ControlCenterList.backupOnce(to: Self.backupURL)
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var seen = Set<String>()
        var listed: [MenuApp] = []
        var elsewhere = Set<String>()
        let indicator = PrivacyIndicator.id
        if PrivacyIndicator.isSupported {
            // Listed without an entry too: macOS never makes one for it.
            if sections[indicator] != .disabled, !managed.contains(indicator),
               entries.contains(where: { $0.bundleID == indicator && !$0.isAllowed }) {
                elsewhere.insert(indicator)
            }
            if running.contains(indicator) || sections[indicator] == .disabled || elsewhere.contains(indicator) {
                listed.append(makeApp(indicator))
            }
        }
        for entry in entries where entry.bundleID != ownID && entry.bundleID != indicator && seen.insert(entry.bundleID).inserted {
            let section = sections[entry.bundleID] ?? .visible
            if section == .visible, !entry.isAllowed, !managed.contains(entry.bundleID) {
                elsewhere.insert(entry.bundleID)
                listed.append(makeApp(entry.bundleID))
                continue
            }
            let isRunning = running.contains(entry.bundleID) || entry.itemBundleIDs.contains(where: running.contains)
            guard isRunning || section != .visible else { continue }
            listed.append(makeApp(entry.bundleID))
        }
        // System items. One switched off in System Settings is left out, unless this app switched it off.
        var addable: [MenuApp] = []
        for (id, shown) in ControlCenterModules.read() {
            itemOwners[id] = [id]
            if shown || managed.contains(id) || (sections[id] ?? .visible) != .visible {
                listed.append(makeApp(id))
            } else {
                addable.append(makeApp(id))
            }
        }
        let byName: (MenuApp, MenuApp) -> Bool = { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let sortedAddable = addable.sorted(by: byName)
        let sortedApps = listed.sorted(by: byName)
        if addableModules != sortedAddable { addableModules = sortedAddable }
        if offElsewhere != elsewhere { offElsewhere = elsewhere }
        if apps != sortedApps { apps = sortedApps }
    }

    /// Writes the switches the current state calls for.
    func apply() {
        write(desiredSwitches())
    }

    private func desiredSwitches() -> [String: Bool] {
        var changes: [String: Bool] = [:]
        for id in managed where (sections[id] ?? .visible) == .visible {
            changes[id] = true
        }
        for (id, section) in sections where id != ownID {
            switch section {
            case .visible: break
            case .hidden: changes[id] = hoverShown || clickShown
            case .buried: changes[id] = clickShown
            case .disabled: changes[id] = false
            }
        }
        return changes
    }

    /// On quit, switches back on every app this app switched off, except Disabled ones, which stay
    /// off like a System Settings switch. The privacy indicator comes back even so: System Settings
    /// has no switch for it, so without this app there'd be no way to. `managed` is kept, so the next launch hides them again,
    /// and a crash before this leaves enough to recover.
    /// Returns false if that couldn't be confirmed.
    @discardableResult
    func restoreForQuit() -> Bool {
        let changes = Dictionary(uniqueKeysWithValues: managed
            .filter { sections[$0] != .disabled || $0 == PrivacyIndicator.id }
            .map { ($0, true) })
        pendingIndicatorHide?.cancel()
        PrivacyIndicator.setPillAllowed(true)
        let ok = Self.setSwitches(changes) && PrivacyIndicator.isPillRestored
        accessError = !ok
        // So apply() hides them again if the app stays open after all (a failed update).
        lastWritten = nil
        return ok
    }

    /// Writes app switches and module switches, each to its own place.
    private static func setSwitches(_ changes: [String: Bool]) -> Bool {
        let modules = changes.filter { ControlCenterModules.isModule($0.key) }
        let apps = changes.filter { !ControlCenterModules.isModule($0.key) }
        let appsOK = ControlCenterList.setAllowed(apps)
        return ControlCenterModules.setShown(modules) && appsOK
    }

    private func write(_ changes: [String: Bool]) {
        // Same switches as last time (e.g. hover ending while everything is shown): nothing to do.
        guard changes != lastWritten || accessError || writePending else { return }
        // Order only matters when items reappear: Hidden, then Buried, left of the dot.
        // macOS only reads the order when an item appears, so a pure hide skips it.
        if changes.values.contains(true) { placeLeftOfDot() }
        // An item in Visible can be saved left of the dot (from when it was hidden), so Visible is
        // put in order first and anything coming back lands right of the dot. This also runs on
        // launch, when nothing may be switching on. Visible items already on screen whose slot
        // changed only move once they reappear, so they're cycled after.
        let moved = MenuBarLayout.reorderRightOfDot(ownID: ownID, dividerName: Self.dividerName, ranks: ownerRanks(.visible))
        let reseatVisible = apps(in: .visible).map(\.id)
            .filter { changes[$0] != true && !(itemOwners[$0] ?? [$0]).isDisjoint(with: moved) }
        // Anything being switched off counts as ours before the write, so a write that only partly
        // lands still has it switched back on at quit.
        let switchingOff = changes.filter { !$0.value }.keys
        if !managed.isSuperset(of: switchingOff) { managed.formUnion(switchingOff) }
        let ok = Self.setSwitches(changes)
        accessError = !ok
        writePending = !ok
        // Only after a confirmed write: switched off → ours; restored in Visible → no longer ours.
        guard ok else { return }
        lastWritten = changes
        if let allowed = changes[PrivacyIndicator.id] { PrivacyIndicator.setPillAllowed(allowed) }
        var updated = managed
        for (id, allowed) in changes {
            if !allowed {
                updated.insert(id)
            } else if (sections[id] ?? .visible) == .visible {
                updated.remove(id)
            }
        }
        if updated != managed { managed = updated }
        cycle(reseatVisible)
    }

    /// Names and icons don't change while running; looking them up on every refresh is slow.
    private var appCache: [String: MenuApp] = [:]

    private func makeApp(_ id: String) -> MenuApp {
        if let cached = appCache[id] { return cached }
        let app = id == PrivacyIndicator.id ? PrivacyIndicator.makeApp()
            : ControlCenterModules.isModule(id) ? ControlCenterModules.makeApp(id) : Self.lookUpApp(id)
        appCache[id] = app
        return app
    }

    private static func lookUpApp(_ id: String) -> MenuApp {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        let name = url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
        let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)!
        return MenuApp(id: id, name: name, icon: icon)
    }
}

private enum Defaults {
    static var sections: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "sections") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "sections") }
    }
    static var order: [String] {
        get { UserDefaults.standard.stringArray(forKey: "order") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "order") }
    }
    static var managed: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "managed") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "managed") }
    }
}
