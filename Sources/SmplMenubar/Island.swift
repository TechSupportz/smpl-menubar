import AppKit

/// The island: a floating capsule just under the menu bar, at the top middle of the screen,
/// holding an icon for each Hidden and Buried app that's running, laid out left to right as
/// they'd sit in the bar. Picking one opens that app's menu bar item; clicking anywhere else
/// closes it. It never takes focus, so the app in front stays in front.
@MainActor
final class Island {
    private var panel: NSPanel?
    private var outsideClick: Any?
    var isOpen: Bool { panel?.isVisible == true }

    func show(_ apps: [MenuApp], on screen: NSScreen, pick: @escaping @MainActor (String) -> Void) {
        close()
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        if apps.isEmpty {
            let label = NSTextField(labelWithString: "Nothing hidden")
            label.textColor = .secondaryLabelColor
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            stack.addArrangedSubview(label)
        }
        for app in apps {
            let button = IslandButton(app: app) { [weak self] in
                self?.close()
                // After the button's own click handling has finished.
                DispatchQueue.main.async { pick(app.id) }
            }
            stack.addArrangedSubview(button)
        }

        let size = stack.fittingSize
        let height = max(size.height, 36)
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = height / 2
        background.layer?.masksToBounds = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: background.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: background.centerYAnchor),
        ])

        // Too many to fit across the screen: the row is cut at the edges rather than wrapped.
        let width = min(size.width, screen.frame.width - 40)
        let bar = max(screen.frame.maxY - screen.visibleFrame.maxY, screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        let frame = NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - bar - 8 - height,
                           width: width, height: height)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = background
        panel.orderFrontRegardless()
        self.panel = panel

        // Clicks in other apps close it; clicks on our own items (the island button) handle that themselves.
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func close() {
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
        guard let closing = panel else { return }
        panel = nil
        closing.orderOut(nil)
        // Released a turn later: close() can run from inside one of the panel's own buttons.
        DispatchQueue.main.async { _ = closing }
    }
}

/// One app in the island: its icon, with its name as the tooltip and for VoiceOver.
private final class IslandButton: NSButton {
    private let onPick: @MainActor () -> Void

    init(app: MenuApp, onPick: @escaping @MainActor () -> Void) {
        self.onPick = onPick
        super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        let icon = app.icon.copy() as! NSImage
        icon.size = NSSize(width: 22, height: 22)
        image = icon
        imagePosition = .imageOnly
        isBordered = false
        toolTip = app.name
        setAccessibilityLabel(app.name)
        target = self
        action = #selector(picked)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 24).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func picked() { onPick() }
}
