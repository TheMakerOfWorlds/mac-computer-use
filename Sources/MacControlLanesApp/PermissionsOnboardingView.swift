import AppKit
import MCLContracts
import SwiftUI

enum ArchiveAccess: String {
    case connected = "Readable", denied = "Denied", missing = "Missing", unsupported = "Unsupported"
    case unavailable = "Unavailable"

    var label: String {
        switch self {
        case .connected: "Connected"
        case .denied: "Access needed"
        case .missing: "No local data"
        case .unsupported: "Unsupported location"
        case .unavailable: "Unavailable"
        }
    }
}

enum PermissionsPage: String, CaseIterable {
    case desktop = "Desktop Control", inbox = "Messages & Mail", optional = "Optional Features"
}

@MainActor
final class PermissionsOnboardingModel: ObservableObject {
    @Published private(set) var permissions = PermissionRequester.snapshot()
    @Published private(set) var localCLIPaired = false
    @Published private(set) var isRequesting = false
    @Published private(set) var screenRecordingChanged = false
    @Published private(set) var tabGroups: TabGroupsExtensionStatus?
    @Published private(set) var settingUpTabGroups = false
    @Published private(set) var showAgentCursors: Bool
    @Published var page: PermissionsPage = LocalInbox.tool == nil ? .desktop : .inbox
    @Published var checkRevision = 0
    @Published var requestedDiskAccess = false
    @Published var showAdvanced = false
    @Published var feedback: String?

    var onDone: (() -> Void)?
    var onPairCLI: (() -> Void)?

    private var lastScreenRecordingStatus: PermissionRequester.Status?
    private let cursorManager: AgentCursorOverlayManager

    init(cursorManager: AgentCursorOverlayManager = .shared) {
        self.cursorManager = cursorManager
        showAgentCursors = cursorManager.isEnabled
        cursorManager.observeEnabled { [weak self] value in
            self?.showAgentCursors = value
        }
    }

    func update(permissions _: PermissionSnapshot, localCLIPaired: Bool) {
        let next = PermissionRequester.snapshot()
        if let previous = lastScreenRecordingStatus,
           previous != .granted,
           next.screenRecording == .granted
        {
            screenRecordingChanged = true
        }
        lastScreenRecordingStatus = next.screenRecording
        self.permissions = next
        self.localCLIPaired = localCLIPaired
        showAgentCursors = cursorManager.isEnabled
    }

    func setShowAgentCursors(_ value: Bool) {
        cursorManager.isEnabled = value
    }

    func request(_ permission: PermissionRequester.Permission) {
        guard !isRequesting else { return }
        isRequesting = true
        defer { isRequesting = false }

        _ = PermissionRequester.shared.request(permission)
        switch permission {
        case .accessibility:
            feedback = "Opening Accessibility in System Settings — turn on Mac Control Lanes."
        case .screenRecording:
            feedback = "Opening Screen Recording in System Settings — turn on Mac Control Lanes, then click Restart App."
        case .inputMonitoring:
            feedback = "Opening Input Monitoring — turn on Mac Control Lanes. If it doesn't appear automatically, click Reveal App below and drag the selected app into the list."
        case .eventPosting:
            feedback = "Opening Accessibility — Event Posting shares the Accessibility toggle on macOS."
        case .automation:
            feedback = "macOS asks for App Automation automatically the first time an app is controlled."
        }
        update(permissions: PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown), localCLIPaired: localCLIPaired)
    }

    func enableDiskAccess() {
        requestedDiskAccess = true
        Task {
            if !(await PermissionRequester.shared.openFullDiskAccess()) {
                feedback = "Open System Settings → Privacy & Security → Full Disk Access."
            }
        }
    }

    func revealApp() {
        PermissionRequester.shared.revealAppInFinder()
        feedback = "\(Bundle.main.bundleURL.lastPathComponent) is highlighted in Finder — you can drag it right into any System Settings privacy list."
    }

    func refreshTabGroups() async {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome")
        let status = await Task.detached(priority: .utility) { TabGroupsExtensionStatus.inspect(chromeRoot: root) }.value
        if !Task.isCancelled { tabGroups = status }
    }

    func setUpTabGroups() {
        guard !settingUpTabGroups else { return }
        settingUpTabGroups = true
        Task {
            feedback = await PermissionRequester.shared.openChromeTabGroupsSetup()
            await refreshTabGroups()
            settingUpTabGroups = false
        }
    }

    func relaunch() {
        PermissionRequester.shared.relaunchApp()
    }

    func dismiss() {
        onDone?()
    }

    func pairCLI() {
        onPairCLI?()
    }
}

struct PermissionsOnboardingView: View {
    @ObservedObject var model: PermissionsOnboardingModel

    @AppStorage(InboxSource.messages.key) private var messagesEnabled = false
    @AppStorage(InboxSource.mail.key) private var mailEnabled = false
    @AppStorage(LocalInbox.writeKey) private var writable = false
    @State private var archiveStatus: [InboxSource: ArchiveAccess] = [:]
    @State private var changedSources = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Picker("Permissions", selection: $model.page) {
                ForEach(PermissionsPage.allCases, id: \.self) { page in
                    Text(page.rawValue).tag(page)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .onChange(of: model.page) { model.feedback = nil }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch model.page {
                    case .desktop:
                        requiredSection
                        if model.screenRecordingChanged { relaunchBanner }
                        moreDetailsSection
                    case .inbox:
                        inboxSection
                    case .optional:
                        optionalSection
                    }
                    if let feedback = model.feedback { feedbackBanner(feedback) }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 620)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: 62, height: 62)
                .shadow(color: .black.opacity(0.14), radius: 3, y: 1.5)

            VStack(alignment: .leading, spacing: 3) {
                Text("Mac Control Lanes")
                    .font(.title2.weight(.semibold))
                Text("Choose what paired assistants can access on this Mac.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
    }

    private var requiredSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Desktop Control").font(.headline)
                Spacer()
                statusPill
            }
            Text("These permissions let assistants use app windows. Messages and Mail work independently.")
                .font(.subheadline).foregroundStyle(.secondary)

            permissionRow(
                step: 1,
                permission: .accessibility,
                icon: "hand.raised.fill",
                tint: .blue,
                description: "Click buttons and type into apps in the background without stealing your focus.",
                prominent: model.permissions.accessibility != .granted)

            permissionRow(
                step: 2,
                permission: .screenRecording,
                icon: "rectangle.dashed.badge.record",
                tint: .purple,
                description: "Take screenshots of app windows when your assistant needs to see what's on screen.",
                prominent: model.permissions.accessibility == .granted && model.permissions.screenRecording != .granted)
        }
    }

    private var enabledSources: [InboxSource] {
        var sources: [InboxSource] = []
        if messagesEnabled { sources.append(.messages) }
        if mailEnabled { sources.append(.mail) }
        return sources
    }

    private var inboxSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Messages & Mail").font(.headline)
                Spacer()
                Button {
                    writable.toggle()
                    changedSources = true
                } label: {
                    Label(writable ? "Read & write" : "Read only", systemImage: writable ? "pencil" : "lock.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .foregroundStyle(writable ? Color.black : Color.primary)
                        .background(writable ? Color.yellow : Color.secondary.opacity(0.15), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(writable ? "Switch to read only" : "Allow sending through enabled sources")
            }
            if writable {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agent can send text messages and emails for you").font(.body.weight(.semibold))
                    Text("Agents should ask first unless you already authorized the send, including attachments. macOS may ask for Automation access.")
                        .font(.subheadline)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10).background(Color.yellow.opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
            }
            Text(writable
                ? "All paired desktop clients can read and send through enabled sources while this Mac is unlocked."
                : "All paired desktop clients can read enabled sources while this Mac is unlocked. The inbox tool cannot send or change messages.")
                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            inboxRow(.messages, enabled: $messagesEnabled, icon: "message.fill",
                     detail: "List chats and search or read local iMessage and SMS history.")
            inboxRow(.mail, enabled: $mailEnabled, icon: "envelope.fill",
                     detail: "Search mailboxes and read downloaded email and attachments.")
            diskAccessCard
            if changedSources {
                Text("Reconnect your AI client to refresh its tools. Restrictions take effect immediately.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var diskAccessCard: some View {
        let states = enabledSources.compactMap { archiveStatus[$0] }
        let denied = states.contains(.denied)
        let connected = states.contains(.connected)
        let checking = states.count < enabledSources.count
        return VStack(alignment: .leading, spacing: 8) {
            Label("Full Disk Access", systemImage: "internaldrive")
                .font(.body.weight(.semibold))
            if denied {
                Text("In System Settings, enable \(Bundle.main.bundleURL.lastPathComponent). If it’s missing, drag the selected app from Finder into the list. Approve the change when macOS asks.")
                HStack {
                    Button("Enable Full Disk Access…", action: model.enableDiskAccess)
                        .buttonStyle(.borderedProminent)
                    if model.requestedDiskAccess {
                        Button("Restart App", action: model.relaunch)
                            .help("Restart if you already granted access and macOS hasn’t restarted the app.")
                    }
                }
            } else if checking {
                Text("Checking access on this Mac…")
            } else if connected {
                Label("Verified on this Mac", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if enabledSources.isEmpty {
                Text("Turn on a source to check access. Desktop Control permissions are optional for inbox reads.")
            }
            Text("macOS grants access to the entire app. The switches above limit which sources the inbox tool can access.")
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.68), in: RoundedRectangle(cornerRadius: 12))
    }

    private func inboxRow(_ source: InboxSource, enabled: Binding<Bool>, icon: String, detail: String) -> some View {
        let state = enabled.wrappedValue ? archiveStatus[source] : nil
        let description = switch state {
        case .missing: "Open \(source.rawValue) and let it sync to this Mac, then return here."
        case .unavailable: "Couldn’t open the local archive. Check sync and Command Line Tools, then return here."
        case .unsupported: "The archive must be in its original location on this Mac."
        default: detail
        }
        return setupRow(title: source.rawValue, icon: icon, tint: source == .messages ? .green : .blue,
                        description: description, granted: state == .connected) {
            HStack(spacing: 10) {
                if enabled.wrappedValue {
                    if let state {
                        Label(state.label, systemImage: state == .connected ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(state == .connected ? Color.green : Color.orange)
                    } else {
                        ProgressView().controlSize(.small).accessibilityLabel("Checking access")
                    }
                }
                Toggle(source.rawValue, isOn: enabled).labelsHidden().toggleStyle(.switch)
            }
        }
        .onChange(of: enabled.wrappedValue) {
            changedSources = true
            if enabledSources.isEmpty { writable = false }
        }
        .task(id: enabled.wrappedValue ? model.checkRevision : -1) {
            guard enabled.wrappedValue else { archiveStatus[source] = nil; return }
            let status = await LocalInbox.worker.check(source)
            if !Task.isCancelled {
                archiveStatus[source] = ArchiveAccess(rawValue: status) ?? .unavailable
            }
        }
    }

    private var optionalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Optional Features").font(.headline)

            permissionRow(
                step: nil,
                permission: .inputMonitoring,
                icon: "keyboard.badge.eye",
                tint: .orange,
                description: "Detects if you touch your keyboard or mouse during Locked Use and relocks right away.",
                prominent: false)

            setupRow(title: "Show Agent Cursors", icon: "cursorarrow.motionlines", tint: .blue,
                     description: "Shows a translucent, color-coded cursor for each active assistant so you can see what it's doing.") {
                Toggle("Show Agent Cursors", isOn: Binding(
                    get: { model.showAgentCursors },
                    set: { model.setShowAgentCursors($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            setupRow(title: "Chrome Colored Tab Groups", icon: "rectangle.stack.badge.plus", tint: .indigo,
                     description: "Groups automated Chrome tabs into colored tabs so you can tell them apart from yours.") {
                if let status = model.tabGroups {
                    VStack(alignment: .trailing, spacing: 4) {
                        if status.loaded > 0 {
                            Label("Loaded (\(status.loaded))", systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.green)
                                .help("Enabled in \(status.loaded) of \(status.profiles) Chrome profiles. This does not check the native connection.")
                        }
                        if status.loaded == 0 || status.loaded < status.profiles {
                            Button(status.loaded == 0 ? "Set Up" : "Add More", action: model.setUpTabGroups)
                                .buttonStyle(.bordered)
                                .controlSize(status.loaded == 0 ? .regular : .small)
                                .disabled(model.settingUpTabGroups)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking Chrome profiles")
                }
            }
        }
    }

    private func permissionRow(
        step: Int?,
        permission: PermissionRequester.Permission,
        icon: String,
        tint: Color,
        description: String,
        prominent: Bool) -> some View
    {
        let status = model.permissions.status(for: permission)
        let isGranted = status == .granted
        return setupRow(title: permission.title, step: step, icon: isGranted ? "checkmark" : icon,
                        tint: isGranted ? .green : tint, description: description, granted: isGranted) {
            if isGranted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.green)
            } else if prominent {
                Button("Allow") { model.request(permission) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isRequesting)
            } else {
                Button("Allow") { model.request(permission) }
                    .buttonStyle(.bordered)
                    .disabled(model.isRequesting)
            }
        }
    }

    private func setupRow(title: String, step: Int? = nil, icon: String, tint: Color, description: String,
                          granted: Bool = false, @ViewBuilder action: () -> some View) -> some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.13))
                    .frame(width: 38, height: 38)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let step {
                        Text("Step \(step)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    Text(title)
                        .font(.body.weight(.semibold))
                }
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)
            action()
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.68), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(granted ? Color.green.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private var moreDetailsSection: some View {
        DisclosureGroup(isExpanded: $model.showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                detailRow(
                    title: "Event Posting",
                    status: model.permissions.eventPosting == .granted ? "Allowed" : "Follows Accessibility",
                    granted: model.permissions.eventPosting == .granted,
                    actionTitle: "Settings")
                {
                    model.request(.eventPosting)
                }
                detailRow(
                    title: "App Automation",
                    status: "Prompted per app",
                    granted: nil,
                    actionTitle: "Settings")
                {
                    _ = PermissionRequester.shared.openSettings(for: .automation)
                }
                detailRow(
                    title: "Local Assistant Link",
                    status: model.localCLIPaired ? "Connected" : "Not connected",
                    granted: model.localCLIPaired,
                    actionTitle: model.localCLIPaired ? nil : "Connect")
                {
                    model.pairCLI()
                }
            }
            .padding(.top, 8)
        } label: {
            Text("More details")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private func detailRow(
        title: String,
        status: String,
        granted: Bool?,
        actionTitle: String?,
        action: @escaping () -> Void) -> some View
    {
        HStack {
            Text(title)
                .font(.caption.weight(.medium))
            Spacer()
            Text(status)
                .font(.caption)
                .foregroundStyle(granted == true ? .green : .secondary)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if model.page == .inbox {
                if !enabledSources.isEmpty {
                    Button("Check Again") { model.checkRevision += 1 }
                        .disabled(enabledSources.contains { archiveStatus[$0] == nil })
                }
            } else if (model.page == .desktop && !model.permissions.requiredPermissionsGranted) ||
                        (model.page == .optional && model.permissions.inputMonitoring != .granted) {
                Button("Reveal App", action: model.revealApp)
            }
            Spacer()
            if model.page == .desktop {
                // macOS may hide a new grant from a running app, so this can't wait for one to appear.
                Button("Restart App", action: model.relaunch)
            }
            Button("Done", action: model.dismiss)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
    }

    private var statusPill: some View {
        let ready = model.permissions.requiredPermissionsGranted
        let left = model.permissions.requiredRemainingCount
        return Label(
            ready ? "All Set" : "\(left) \(left == 1 ? "step" : "steps") left",
            systemImage: ready ? "checkmark.circle.fill" : "circle.dashed")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(ready ? .green : .orange)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background((ready ? Color.green : Color.orange).opacity(0.13), in: Capsule())
    }

    private func feedbackBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)
                .padding(.top, 1)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var relaunchBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Restart needed for Screen Recording")
                    .font(.caption.weight(.semibold))
                Text("macOS requires restarting Mac Control Lanes after enabling Screen Recording.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Restart App", action: model.relaunch)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(12)
        .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private final class PermissionsOnboardingWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class PermissionsWindowController: NSWindowController, NSWindowDelegate {
    static let contentSize = NSSize(width: 560, height: 620)

    private let model = PermissionsOnboardingModel()
    private var refreshTask: Task<Void, Never>?
    private var tabGroupsTask: Task<Void, Never>?

    var windowIfLoaded: NSWindow? { window }

    init() {
        let panel = PermissionsOnboardingWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        panel.title = "Setup & Permissions"
        panel.isReleasedWhenClosed = false
        panel.titlebarAppearsTransparent = false
        panel.titleVisibility = .visible
        panel.isOpaque = true
        panel.backgroundColor = .windowBackgroundColor
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.moveToActiveSpace]
        super.init(window: panel)
        panel.delegate = self
        model.onDone = { [weak self] in self?.closeWindow() }
        let hosting = NSHostingController(rootView: PermissionsOnboardingView(model: model))
        hosting.view.frame = NSRect(origin: .zero, size: Self.contentSize)
        panel.contentViewController = hosting
        panel.setContentSize(Self.contentSize)
    }

    required init?(coder: NSCoder) { nil }

    func present(permissions: PermissionSnapshot, localCLIPaired: Bool, onPairCLI: @escaping () -> Void) {
        model.onPairCLI = onPairCLI
        model.update(permissions: permissions, localCLIPaired: localCLIPaired)
        guard let panel = window else { return }
        panel.setContentSize(Self.contentSize)
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main ?? NSScreen.screens.first
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        } else {
            panel.center()
        }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        startPolling()
    }

    func closeWindow() {
        window?.close()
    }

    func update(_ permissions: PermissionSnapshot, localCLIPaired: Bool) {
        model.update(permissions: permissions, localCLIPaired: localCLIPaired)
    }

    func setUpTabGroups() { model.page = .optional; model.setUpTabGroups() }

    func windowDidBecomeKey(_ notification: Notification) {
        model.checkRevision += 1
        tabGroupsTask?.cancel()
        tabGroupsTask = Task { [model] in await model.refreshTabGroups() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        true
    }

    func windowWillClose(_ notification: Notification) {
        tabGroupsTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func startPolling() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.window?.isVisible == true {
                self.model.update(
                    permissions: PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown),
                    localCLIPaired: self.model.localCLIPaired)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    deinit {
        refreshTask?.cancel()
    }
}
