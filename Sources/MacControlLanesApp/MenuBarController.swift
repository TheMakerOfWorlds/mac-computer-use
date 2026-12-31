import AppKit
import MCLContracts
import Observation
import ServiceManagement

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate, NSApplicationDelegate {
    private let runtime: BrokerRuntime
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu(title: "Mac Control Lanes")
    private let advancedMenu = NSMenu(title: "Advanced")
    private let login: SMAppService
    private let loginPlistAvailable: Bool
    private let onboarding: PermissionsWindowController

    private let summary = NSMenuItem()
    private var setupItem = NSMenuItem()
    private var pause = NSMenuItem()
    private var loginItem = NSMenuItem()
    private var cursorToggle = NSMenuItem()

    // Advanced submenu items (kept out of the main menu so non-technical users see a clean dropdown)
    private let sessions = NSMenuItem(), gui = NSMenuItem(), grants = NSMenuItem(), vm = NSMenuItem()
    private var pair = NSMenuItem(), pairCLI = NSMenuItem(), revoke = NSMenuItem()
    private let lockedUseMenu = NSMenu(title: "Locked Use")
    private let lockedUseState = NSMenuItem(), lockedUseToggle = NSMenuItem(), lockedUseRelock = NSMenuItem()

    private var loginPending = false
    private var menuOpen = false
    private var refreshTask: Task<Void, Never>?
    private var cursorObserverID: UUID?

    init(runtime: BrokerRuntime, bundleID: String) {
        self.runtime = runtime
        self.onboarding = PermissionsWindowController()
        login = SMAppService.agent(plistName: "\(bundleID).login.plist")
        loginPlistAvailable = FileManager.default.isReadableFile(atPath: Self.loginPlistURL(bundleID: bundleID).path)
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        advancedMenu.autoenablesItems = false

        // Clean, non-technical top-level dropdown
        summary.isEnabled = false
        menu.addItem(summary)
        menu.addItem(.separator())

        setupItem = action(in: menu, "Setup & Permissions…", #selector(showPermissions), symbol: "checkmark.shield")
        let share = action(in: menu, "Share on GitHub", #selector(openRepository), symbol: "square.and.arrow.up")
        share.toolTip = "Open the project on GitHub to share its link"
        pause = action(in: menu, "Pause Control", #selector(togglePause), symbol: "pause.circle")
        loginItem = action(in: menu, "Start at Login", #selector(toggleLogin), symbol: "arrow.clockwise.circle")
        cursorToggle = action(in: menu, "Show Agent Cursors", #selector(toggleAgentCursors), symbol: "cursorarrow.motionlines")

        menu.addItem(.separator())

        // Advanced submenu for power users & developers
        let advancedParent = menu.addItem(withTitle: "Advanced", action: nil, keyEquivalent: "")
        advancedParent.image = menuImage(symbol: "slider.horizontal.3", description: "Advanced")
        for line in [sessions, gui, grants, vm] { line.isEnabled = false; advancedMenu.addItem(line) }
        advancedMenu.addItem(.separator())
        if runtime.lockedUse != nil { installLockedUseMenu(in: advancedMenu) }
        _ = action(in: advancedMenu, "Chrome Tab Groups Setup…", #selector(setUpTabGroups), symbol: "rectangle.stack.badge.plus")
        pairCLI = action(in: advancedMenu, "Reconnect Local CLI (lanesctl)…", #selector(pairLocalCLI), symbol: "terminal")
        pair = action(in: advancedMenu, "Pair External Client…", #selector(pairClient), symbol: "person.badge.plus")
        revoke = action(in: advancedMenu, "Revoke All Paired Clients", #selector(revokeClients), symbol: "person.crop.circle.badge.xmark")
        advancedMenu.addItem(.separator())
        _ = action(in: advancedMenu, "Open Config Folder", #selector(openFolder), symbol: "folder")
        menu.setSubmenu(advancedMenu, for: advancedParent)

        menu.addItem(.separator())
        _ = action(in: menu, "Quit Mac Control Lanes", #selector(quit), key: "q", symbol: "power")

        item.menu = menu
        applyLoginDefaultOnce()
        cursorObserverID = AgentCursorOverlayManager.shared.observeEnabled { [weak self] _ in
            self?.refreshCursorToggle()
        }
        observeState()
    }

    private func action(in targetMenu: NSMenu, _ title: String, _ selector: Selector, key: String = "", symbol: String? = nil) -> NSMenuItem {
        let entry = targetMenu.addItem(withTitle: title, action: selector, keyEquivalent: key)
        entry.target = self
        if let symbol { entry.image = menuImage(symbol: symbol, description: title) }
        return entry
    }

    private func observeState() {
        let snapshot = withObservationTracking { runtime.state.current } onChange: { [weak self] in
            Task { @MainActor in self?.observeState() }
        }
        let perms = PermissionRequester.snapshot()
        let needsSetup = !perms.requiredPermissionsGranted
        let stateText: String
        if snapshot.isPaused {
            stateText = "Paused"
        } else if needsSetup {
            let left = perms.requiredRemainingCount
            stateText = "Desktop Control (\(left) \(left == 1 ? "permission" : "permissions") left)"
        } else {
            stateText = "Desktop Control Ready"
        }

        item.button?.image = statusImage(paused: snapshot.isPaused, needsSetup: needsSetup)
        item.button?.toolTip = "Mac Control Lanes — \(stateText)"

        summary.title = stateText
        summary.image = menuImage(
            symbol: snapshot.isPaused ? "pause.circle.fill" : (needsSetup ? "exclamationmark.triangle" : "checkmark.circle.fill"),
            description: stateText)

        setupItem.title = "Permissions…"
        setupItem.image = menuImage(symbol: needsSetup ? "exclamationmark.shield" : "checkmark.shield", description: setupItem.title)

        pause.title = snapshot.isPaused ? "Resume Control" : "Pause Control"
        pause.image = menuImage(symbol: snapshot.isPaused ? "play.circle" : "pause.circle", description: pause.title)

        // Advanced diagnostic lines
        sessions.title = "Active sessions: \(snapshot.activeSessions) · Paired clients: \(snapshot.pairedClients)"
        gui.title = "Desktop session: \(snapshot.sessionState.rawValue)"
        let count = [snapshot.permissions.accessibility, snapshot.permissions.eventSynthesis, snapshot.permissions.screenRecording].filter { $0 == .granted }.count
        grants.title = "Desktop grants: \(count)/3"
        vm.title = "VM lane: \(snapshot.vm.rawValue.replacingOccurrences(of: "_", with: " "))"

        pair.isEnabled = !snapshot.isPaused
        pairCLI.isEnabled = !snapshot.isPaused
        revoke.isEnabled = snapshot.pairedClients > 0
        if onboarding.isWindowLoaded { onboarding.update(snapshot.permissions, localCLIPaired: runtime.state.localCLIPaired) }
    }

    private func menuImage(symbol: String, description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        image?.isTemplate = true
        return image
    }

    private func statusImage(paused: Bool, needsSetup: Bool) -> NSImage? {
        Self.makeStatusImage(paused: paused, needsSetup: needsSetup)
    }

    static func makeStatusImage(paused: Bool, needsSetup: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let alpha: CGFloat = paused ? 0.42 : 1.0
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.black.withAlphaComponent(alpha).setFill()
            Self.roundedPolygonPath([
                (CGPoint(x: 2.0, y: 2.0), 0.55),
                (CGPoint(x: 11.4, y: 11.2), 1.0),
                (CGPoint(x: 7.4, y: 11.4), 0.65),
                (CGPoint(x: 9.5, y: 15.6), 0.9),
                (CGPoint(x: 7.5, y: 16.5), 0.9),
                (CGPoint(x: 5.4, y: 12.3), 0.65),
                (CGPoint(x: 2.0, y: 15.1), 1.0),
            ]).fill()
            Self.sparklePath(center: CGPoint(x: 13.4, y: 4.8), radius: 3.1).fill()
            Self.sparklePath(center: CGPoint(x: 15.2, y: 9.8), radius: 1.75).fill()
            if needsSetup && !paused {
                NSBezierPath(ovalIn: NSRect(x: 13.4, y: 13.4, width: 3.2, height: 3.2)).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Mac Control Lanes"
        return image
    }

    private static func roundedPolygonPath(_ vertices: [(point: CGPoint, radius: CGFloat)]) -> NSBezierPath {
        let count = vertices.count
        guard count >= 3 else { return NSBezierPath() }
        let path = NSBezierPath()
        for i in 0..<count {
            let prev = vertices[(i - 1 + count) % count].point
            let curr = vertices[i].point
            let next = vertices[(i + 1) % count].point
            let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
            let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
            let len1 = hypot(v1.x, v1.y)
            let len2 = hypot(v2.x, v2.y)
            let r = min(vertices[i].radius, len1 * 0.35, len2 * 0.35)
            let start = CGPoint(x: curr.x + (v1.x / len1) * r, y: curr.y + (v1.y / len1) * r)
            let end = CGPoint(x: curr.x + (v2.x / len2) * r, y: curr.y + (v2.y / len2) * r)
            if i == 0 { path.move(to: start) } else { path.line(to: start) }
            path.curve(to: end, controlPoint1: curr, controlPoint2: curr)
        }
        path.close()
        return path
    }

    private static func sparklePath(center: CGPoint, radius r: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        let cx = center.x, cy = center.y, c = r * 0.22
        path.move(to: CGPoint(x: cx, y: cy - r))
        path.curve(to: CGPoint(x: cx + r, y: cy), controlPoint1: CGPoint(x: cx + c, y: cy - c), controlPoint2: CGPoint(x: cx + c, y: cy - c))
        path.curve(to: CGPoint(x: cx, y: cy + r), controlPoint1: CGPoint(x: cx + c, y: cy + c), controlPoint2: CGPoint(x: cx + c, y: cy + c))
        path.curve(to: CGPoint(x: cx - r, y: cy), controlPoint1: CGPoint(x: cx - c, y: cy + c), controlPoint2: CGPoint(x: cx - c, y: cy + c))
        path.curve(to: CGPoint(x: cx, y: cy - r), controlPoint1: CGPoint(x: cx - c, y: cy - c), controlPoint2: CGPoint(x: cx - c, y: cy - c))
        path.close()
        return path
    }

    func menuWillOpen(_ menu: NSMenu) { menuOpen = true; refreshLogin(); refreshLockedUse(); pollWhileVisible() }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    private func pollWhileVisible() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            repeat {
                guard let self else { return }
                await runtime.refreshStatus()
                try? await Task.sleep(for: .seconds(3))
            } while !Task.isCancelled && (self?.menuOpen == true || self?.onboarding.windowIfLoaded?.isVisible == true)
        }
    }

    static func loginPlistURL(bundleURL: URL = Bundle.main.bundleURL, bundleID: String) -> URL {
        bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(bundleID).login.plist")
    }

    static func isLoginItemAvailable(status: SMAppService.Status, plistExists: Bool) -> Bool {
        switch status {
        case .enabled, .requiresApproval, .notRegistered:
            return true
        case .notFound:
            // macOS returns .notFound before a LaunchAgent has ever been registered in BTM;
            // enable the menu item whenever the bundled LaunchAgents plist is present.
            return plistExists
        @unknown default:
            return plistExists
        }
    }

    static func shouldRegisterLoginItem(for status: SMAppService.Status) -> Bool {
        switch status {
        case .enabled, .requiresApproval:
            return false
        case .notRegistered, .notFound:
            return true
        @unknown default:
            return true
        }
    }

    /// Start at Login is on by default: turned on once, the first time this app runs, and never again after that,
    /// so a user who switches it off keeps it off.
    static let loginDefaultAppliedKey = "LoginItemDefaultApplied"

    static func shouldApplyLoginDefault(alreadyApplied: Bool, status: SMAppService.Status, plistExists: Bool) -> Bool {
        !alreadyApplied && isLoginItemAvailable(status: status, plistExists: plistExists) && shouldRegisterLoginItem(for: status)
    }

    private func applyLoginDefaultOnce(defaults: UserDefaults = .standard) {
        let applied = defaults.bool(forKey: Self.loginDefaultAppliedKey)
        let status = login.status
        guard !applied, Self.isLoginItemAvailable(status: status, plistExists: loginPlistAvailable) else { return }
        defaults.set(true, forKey: Self.loginDefaultAppliedKey)
        if Self.shouldApplyLoginDefault(alreadyApplied: applied, status: status, plistExists: loginPlistAvailable) {
            try? login.register()  // a failure leaves the menu toggle for the user; no alert at launch
        }
    }

    private func refreshLogin() {
        let status = login.status
        loginItem.state = status == .enabled ? .on : status == .requiresApproval ? .mixed : .off
        loginItem.title = status == .requiresApproval ? "Start at Login (Approval Required)" : "Start at Login"
        loginItem.isEnabled = !loginPending && Self.isLoginItemAvailable(status: status, plistExists: loginPlistAvailable)
        refreshCursorToggle()
    }

    private func refreshCursorToggle() {
        cursorToggle.state = AgentCursorOverlayManager.shared.isEnabled ? .on : .off
    }

    @objc private func togglePause() {
        do { try runtime.state.setPaused(!runtime.state.snapshot().isPaused) } catch { storageAlert() }
    }

    @objc private func openRepository() {
        guard let url = URL(string: "https://github.com/TheMakerOfWorlds/mac-computer-use") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func showPermissions() {
        onboarding.present(
            permissions: runtime.state.snapshot().permissions,
            localCLIPaired: runtime.state.localCLIPaired,
            onPairCLI: { [weak self] in self?.pairLocalCLI() })
        pollWhileVisible()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPermissions()
        return false
    }

    func presentOnboardingIfNeeded() {
        if ProcessInfo.processInfo.environment["MCL_SHOW_PERMISSIONS"] == "1" {
            showPermissions()
            return
        }
        guard ProcessInfo.processInfo.environment["MCL_STATE_DIR"] == nil else { return }
        guard !PermissionRequester.snapshot().requiredPermissionsGranted else { return }
        showPermissions()
    }

    @objc private func setUpTabGroups() {
        showPermissions()
        onboarding.setUpTabGroups()
    }

    @objc private func pairLocalCLI() {
        let dialog = NSAlert()
        dialog.messageText = "Reconnect local assistant CLI?"
        dialog.informativeText = "This generates a fresh local credential for lanesctl on this Mac."
        dialog.addButton(withTitle: "Cancel"); dialog.addButton(withTitle: "Reconnect")
        guard dialog.runModal() == .alertSecondButtonReturn else { return }
        do {
            let path = ProcessInfo.processInfo.environment["MCL_CONFIG_DIR"] ?? NSHomeDirectory() + "/.config/mac-control-lanes"
            guard path.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
            try runtime.state.pairLocalCLI(config: URL(fileURLWithPath: path, isDirectory: true))
        } catch { storageAlert() }
    }

    @objc private func pairClient() {
        let confirmation = NSAlert()
        confirmation.messageText = "Pair a new external client?"
        confirmation.informativeText = "Anyone with this token can connect as that client. Share it only with software you trust."
        confirmation.addButton(withTitle: "Cancel")
        confirmation.addButton(withTitle: "Create Token")
        guard confirmation.runModal() == .alertSecondButtonReturn else { return }
        do {
            let credential = try runtime.state.approveClient()
            let alert = NSAlert()
            alert.messageText = "Copy the token into your trusted client"
            alert.informativeText = "Set MCL_CLIENT_ID to \(credential.id.uuidString). Save the token below in your client’s private token file. It won’t be shown again."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 390, height: 26))
            field.stringValue = credential.token
            field.isEditable = false
            field.isSelectable = true
            field.lineBreakMode = .byClipping
            alert.accessoryView = field
            alert.addButton(withTitle: "Done")
            alert.runModal()
            field.stringValue = ""
        } catch { storageAlert() }
    }

    @objc private func revokeClients() {
        let alert = NSAlert()
        alert.messageText = "Revoke all paired clients?"
        alert.informativeText = "Existing connections lose access immediately. Each client will need a new token."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Revoke All")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do { try runtime.state.revoke() } catch { storageAlert() }
    }

    private func storageAlert() {
        let alert = NSAlert()
        alert.messageText = "The pairing change could not be saved"
        alert.informativeText = "Check ownership, permissions, and free space in the broker’s Application Support folder before restarting it."
        alert.runModal()
    }

    @objc private func toggleLogin() {
        guard !loginPending else { return }
        loginPending = true
        UserDefaults.standard.set(true, forKey: Self.loginDefaultAppliedKey)
        refreshLogin()
        Task {
            defer { loginPending = false; refreshLogin() }
            do {
                if Self.shouldRegisterLoginItem(for: login.status) {
                    try login.register()
                    if login.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
                } else {
                    nonisolated(unsafe) let service = login  // SMAppService is thread-safe; older Swift 6 compilers reject sending it
                    try await service.unregister()
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "Start at Login could not be changed"
                alert.informativeText = "Check the installed app and its entry in System Settings → General → Login Items.\n\n\(error.localizedDescription)"
                alert.runModal()
            }
        }
    }

    @objc private func toggleAgentCursors() {
        AgentCursorOverlayManager.shared.isEnabled.toggle()
        refreshCursorToggle()
    }

    @objc private func openFolder() {
        let path = ProcessInfo.processInfo.environment["MCL_CONFIG_DIR"] ?? NSHomeDirectory() + "/.config/mac-control-lanes"
        let url = URL(fileURLWithPath: path, isDirectory: true)
        do {
            guard path.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true, NSWorkspace.shared.open(url) else { throw CocoaError(.fileReadUnknown) }
        } catch {
            let alert = NSAlert(); alert.messageText = "The config folder could not be opened"; alert.runModal()
        }
    }

    @objc private func quit() {
        runtime.lockedUse?.shutdown()
        NSApp.terminate(nil)
    }

    // MARK: Locked Use (opt-in; host broker only)

    private func installLockedUseMenu(in parentMenu: NSMenu) {
        let parent = parentMenu.addItem(withTitle: "Locked Use", action: nil, keyEquivalent: "")
        parent.image = menuImage(symbol: "lock.shield", description: "Locked Use")
        lockedUseMenu.autoenablesItems = false
        lockedUseState.isEnabled = false
        lockedUseMenu.addItem(lockedUseState)
        lockedUseMenu.addItem(.separator())
        for (entry, title, selector) in [(lockedUseToggle, "Enable Locked Use…", #selector(toggleLockedUse)),
                                         (lockedUseRelock, "Relock Now", #selector(relockNow))] {
            entry.title = title
            entry.action = selector
            entry.target = self
            lockedUseMenu.addItem(entry)
        }
        parentMenu.setSubmenu(lockedUseMenu, for: parent)
        refreshLockedUse()
    }

    private func refreshLockedUse() {
        guard let coordinator = runtime.lockedUse else { return }
        let status = coordinator.status()
        lockedUseState.title = "Status: " + LockedUseCoordinator.menuTitle(for: status)
        lockedUseToggle.title = status.enabled ? "Disable Locked Use" : "Enable Locked Use…"
        lockedUseToggle.state = status.enabled ? .on : .off
        lockedUseToggle.isEnabled = status.installed || status.enabled
        lockedUseRelock.isEnabled = true
    }

    @objc private func toggleLockedUse() {
        guard let coordinator = runtime.lockedUse else { return }
        let enable = !coordinator.status().enabled
        if enable {
            let alert = NSAlert()
            alert.messageText = "Allow your assistant while your Mac is locked?"
            alert.informativeText = "Your Mac will stay covered by a privacy screen during automated work. Pressing any key or moving the mouse locks it right away."
            alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Enable Locked Use")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        do { try coordinator.setEnabled(enable) } catch {
            let alert = NSAlert()
            alert.messageText = enable ? "Locked Use could not be enabled" : "Locked Use could not be disabled"
            alert.informativeText = enable ? "Install it first with sudo lanesctl locked-use install, then try again." : "Check the app's Application Support folder, then try again."
            alert.runModal()
        }
        refreshLockedUse()
    }

    @objc private func relockNow() {
        runtime.lockedUse?.relockNow()
        refreshLockedUse()
    }
}
