import AppKit
import Observation
import Security

/// Looks for a newer release on GitHub once a day, and installs it by itself, or only when
/// you say so with Update Automatically off.
/// These are the app's only network requests.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    /// A release newer than this app, if the last check found one.
    private(set) var available: Release?
    private(set) var isInstalling = false
    /// Update Automatically: install without asking, once nobody is using the app. On unless
    /// switched off in the dot's menu.
    var isAutomatic = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isAutomatic, forKey: "autoUpdate")
            automaticFailed = false
            installIfAutomatic()
        }
    }
    /// The app on disk is now the new version. Nothing protected may be written from here on:
    /// the running code no longer matches the bundle macOS checks for Full Disk Access.
    private(set) var hasReplacedApp = false

    /// Whether a restart would go unnoticed: Arrange is closed and nothing is revealed.
    @ObservationIgnored var isIdle: () -> Bool = { false }
    /// Whether quitting now would lose nothing: no drag is settling and no alert is open.
    @ObservationIgnored var canQuit: () -> Bool = { false }
    /// Switches every hidden item back on before the app is replaced, as quitting does.
    /// False if that couldn't be confirmed, which stops the update.
    @ObservationIgnored var restoreItems: () -> Bool = { false }
    /// Hides them again if replacing the app failed.
    @ObservationIgnored var hideItems: () -> Void = {}

    @ObservationIgnored private var lastCheck = Date.distantPast
    /// The check under way, shared by everyone who asks meanwhile.
    @ObservationIgnored private var checking: Task<Void, Error>?
    /// Check for Updates… was chosen and hasn't answered yet, so nothing installs by itself.
    @ObservationIgnored private var isAnswering = false
    @ObservationIgnored private var staged: (version: String, app: URL, folder: URL)?
    /// An automatic install failed; it waits for the next daily check instead of retrying every tick.
    @ObservationIgnored private var automaticFailed = false

    /// Passed to the new version after an automatic update, so it doesn't open Arrange.
    static let quietLaunchArgument = "--after-automatic-update"

    struct Release: Sendable {
        let version: String
        let page: URL
        let zip: URL
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static let releasesPage = URL(string: "https://github.com/TechSupportz/smpl-menubar/releases/latest")!

    /// Running from the app bundle, not the bare executable `swift run` starts, whose "bundle"
    /// is the whole build folder.
    private static var isInstalledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier == "com.tnitish.smpl-menubar"
    }

    /// Signed like a release. Builds from source never replace themselves unasked: the release's
    /// signature differs, so it would also need Full Disk Access again.
    private static let isReleaseBuild: Bool = {
        var code: SecCode?
        var rule: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule
        else { return false }
        return SecCodeCheckValidity(code, [], rule) == errSecSuccess
    }()

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Checks now, then daily. The timer runs more often because it doesn't count time asleep,
    /// and so an automatic install gets another go if the app was in use.
    func start() {
        guard Self.isInstalledApp else { return }
        tick()
        Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            MainActor.assumeIsolated { Updater.shared.tick() }
        }.tolerance = 60
    }

    /// Quiet: a failed check, such as when offline, is tried again at the next tick.
    private func tick() {
        guard checking == nil, !isInstalling else { return }
        guard Date().timeIntervalSince(lastCheck) >= 24 * 3600 else { return installIfAutomatic() }
        Task {
            try? await check()
            installIfAutomatic()
        }
    }

    private func installIfAutomatic() {
        guard isAutomatic, Self.isReleaseBuild, !automaticFailed, !isAnswering, !isInstalling,
              let release = available, isIdle() else { return }
        Task { await install(release, quietly: true) }
    }

    private func check() async throws {
        if let checking { return try await checking.value }
        let task = Task { try await fetchLatest() }
        checking = task
        defer { checking = nil }
        try await task.value
    }

    private func fetchLatest() async throws {
        let latest = try await Self.latestRelease()
        lastCheck = Date()
        automaticFailed = false
        available = Self.isNewer(latest.version, than: Self.currentVersion) ? latest : nil
    }

    /// Check for Updates… in the menu: always says what it found.
    func checkNow() {
        guard !isInstalling, !isAnswering else { return }
        isAnswering = true
        Task {
            defer { isAnswering = false }
            do {
                try await check()
            } catch {
                showError("Couldn’t check for updates", error)
                return
            }
            if available != nil {
                offer()
            } else {
                let alert = NSAlert()
                alert.messageText = "You’re up to date"
                alert.informativeText = "smpl.menubar \(Self.currentVersion) is the latest version."
                NSApp.activate()
                alert.runModal()
            }
        }
    }

    /// The menu's prompt. Asks before installing, since the app restarts and hidden items show for a moment.
    func offer() {
        guard let release = available, !isInstalling else { return }
        let alert = NSAlert()
        alert.messageText = "smpl.menubar \(release.version) is available"
        alert.informativeText = "You have \(Self.currentVersion). The app will restart, and your hidden items will show for a moment."
        alert.addButton(withTitle: "Update")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "What’s New")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn: installAvailable()
        case .alertThirdButtonReturn: NSWorkspace.shared.open(release.page)
        default: break
        }
    }

    func installAvailable() {
        guard let release = available else { return }
        Task { await install(release) }
    }

    /// Quietly: no alerts, and if the app is in use once the download is ready, it's kept for the next tick.
    private func install(_ release: Release, quietly: Bool = false) async {
        guard !isInstalling else { return }
        isInstalling = true
        defer { isInstalling = false }
        let app = Bundle.main.bundleURL
        do {
            guard Self.isInstalledApp else { throw Failure("Only the installed app can update itself.") }
            let new = try await stagedApp(for: release, replacing: app)
            if quietly {
                guard isIdle(), isAutomatic else { return }
            } else {
                // A drop still settling would be lost, and an open alert would block quitting.
                while !canQuit() { try await Task.sleep(for: .milliseconds(200)) }
            }

            // Everything from here to quitting runs in one go, so no timer writes in between.
            // The reopener goes first: if it can't start, nothing has changed yet.
            let reopener = try Self.reopenAfterQuit(app, arguments: quietly ? [Self.quietLaunchArgument] : [])
            do {
                guard restoreItems() else {
                    throw Failure("Your hidden items couldn’t be switched back on first. Check that smpl.menubar has Full Disk Access.")
                }
                try Self.replace(app, with: new)
            } catch {
                reopener.terminate()
                hideItems()
                throw error
            }
            hasReplacedApp = true
            discardStaged()
            NSApp.terminate(nil)
        } catch {
            discardStaged()
            if quietly { automaticFailed = true } else { showError("Couldn’t install the update", error) }
        }
    }

    /// The verified new app, downloaded unless an earlier automatic try left it ready.
    private func stagedApp(for release: Release, replacing app: URL) async throws -> URL {
        if let staged, staged.version == release.version {
            try await Self.verifyStaged(staged.app, version: release.version)
            return staged.app
        }
        discardStaged()
        // On the same volume as the app, so the swap is a rename.
        let work = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                               appropriateFor: app, create: true)
        do {
            let new = try await Self.download(release, into: work)
            staged = (release.version, new, work)
            return new
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
    }

    func discardStaged() {
        if let staged { try? FileManager.default.removeItem(at: staged.folder) }
        staged = nil
    }

    /// Swaps the apps. If that fails after the old app was already moved aside, puts it back.
    private static func replace(_ app: URL, with new: URL) throws {
        do {
            _ = try FileManager.default.replaceItemAt(app, withItemAt: new, options: .usingNewMetadataOnly)
        } catch {
            if !FileManager.default.fileExists(atPath: app.path),
               let moved = (error as NSError).userInfo["NSFileOriginalItemLocationKey"] as? URL {
                try FileManager.default.moveItem(at: moved, to: app)
            }
            throw error
        }
    }

    private func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Open Download Page")
        NSApp.activate()
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(Self.releasesPage) }
    }

    // MARK: Steps

    /// GitHub's latest release, which is never a draft or prerelease.
    private nonisolated static func latestRelease() async throws -> Release {
        struct Response: Decodable {
            struct Asset: Decodable { let name: String, browser_download_url: URL }
            let tag_name: String, html_url: URL, assets: [Asset]
        }
        let url = URL(string: "https://api.github.com/repos/TechSupportz/smpl-menubar/releases/latest")!
        let (data, response) = try await URLSession(configuration: .ephemeral).data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure("GitHub didn’t answer as expected. Try again later.")
        }
        let latest = try JSONDecoder().decode(Response.self, from: data)
        let version = latest.tag_name.hasPrefix("v") ? String(latest.tag_name.dropFirst()) : latest.tag_name
        guard let zip = latest.assets.first(where: { $0.name == "smpl-menubar-\(version)-universal.zip" }) else {
            throw Failure("The latest release has no download for this app.")
        }
        return Release(version: version, page: latest.html_url, zip: zip.browser_download_url)
    }

    private nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedDescending
    }

    /// Downloads and unpacks the release, and returns the app only once it's verified.
    private nonisolated static func download(_ release: Release, into work: URL) async throws -> URL {
        let (file, response) = try await URLSession(configuration: .ephemeral).download(from: release.zip)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("The download failed. Try again later.") }

        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", file.path, work.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw Failure("The download couldn’t be unpacked.") }

        let app = work.appending(path: "smpl.menubar.app")
        try verify(app, version: release.version)
        return app
    }

    /// The release builds' designated requirement: this app, signed with our Developer ID.
    /// Full Disk Access is granted against the same requirement, so it carries over.
    private nonisolated static let requirement = """
        identifier "com.tnitish.smpl-menubar" and anchor apple generic \
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
        and certificate leaf[subject.OU] = "Q5UAL6TUVS"
        """

    private nonisolated static func verifyStaged(_ app: URL, version: String) async throws {
        try verify(app, version: version)
    }

    /// Refuses anything we didn't sign, an older release passed off as new, and one this macOS can't open.
    private nonisolated static func verify(_ app: URL, version: String) throws {
        // A link would be checked at its target but installed as the link.
        guard try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw Failure("The download isn’t an app, so it wasn’t installed.")
        }
        var code: SecStaticCode?
        var rule: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule,
              SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess
        else { throw Failure("The download isn’t signed by the developer of smpl.menubar, so it wasn’t installed.") }

        let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))
        guard info?["CFBundleShortVersionString"] as? String == version else {
            throw Failure("The download isn’t version \(version), so it wasn’t installed.")
        }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        if let needed = info?["LSMinimumSystemVersion"] as? String,
           isNewer(needed, than: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)") {
            throw Failure("Version \(version) needs macOS \(needed) or later.")
        }
    }

    /// Waits for this process to go, then opens the new app; opening it sooner would only
    /// bring this one forward. Stop it if the app isn't quitting after all.
    private static func reopenAfterQuit(_ app: URL, arguments: [String]) throws -> Process {
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; shift; "
                               + "for try in 1 2 3 4 5; do open \"$@\" && exit; sleep 1; done",
                           "sh", String(ProcessInfo.processInfo.processIdentifier), app.path]
            + (arguments.isEmpty ? [] : ["--args"] + arguments)
        try shell.run()
        return shell
    }
}
