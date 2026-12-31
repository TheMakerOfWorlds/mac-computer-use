import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hid
import MCLContracts
import ScreenCaptureKit

struct TabGroupsExtensionStatus: Equatable, Sendable {
    var loaded = 0
    var profiles = 0

    static func inspect(chromeRoot: URL) -> Self {
        let manager = FileManager.default
        let directories = (try? manager.contentsOfDirectory(at: chromeRoot, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        let localState = dictionary(at: chromeRoot.appendingPathComponent("Local State"))
        let registry = (localState?["profile"] as? [String: Any])?["info_cache"] as? [String: Any]
        var status = Self()
        for directory in directories {
            let name = directory.lastPathComponent
            guard !["Guest Profile", "System Profile"].contains(name), registry?[name] != nil || registry == nil,
                  type(at: directory) == .typeDirectory else { continue }
            let files = ["Secure Preferences", "Preferences"].map { directory.appendingPathComponent($0) }
            status.profiles += 1
            let states = files.compactMap { file -> Bool? in
                guard let extensions = dictionary(at: file)?["extensions"] as? [String: Any],
                      let settings = extensions["settings"] as? [String: Any],
                      let entry = settings[MCLConstants.tabGroupsExtensionID] as? [String: Any] else { return nil }
                if let state = entry["state"], state as? Int != 1 { return false }
                if let reasons = entry["disable_reasons"] {
                    return (reasons as? [Any])?.isEmpty == true || reasons as? Int == 0
                }
                return true
            }
            if states.contains(true), !states.contains(false) { status.loaded += 1 }
        }
        return status
    }

    private static func dictionary(at file: URL) -> [String: Any]? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 32 * 1024 * 1024,
              let data = try? Data(contentsOf: file) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func type(at url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType
    }

    static func prepareFolder(home: URL, resources: URL?) throws -> URL {
        let manager = FileManager.default
        let names = ["background.js", "manifest.json"]
        var folder = home
        for component in [".local", "share", "mac-control-lanes", "tab-groups-extension"] {
            folder.appendPathComponent(component, isDirectory: true)
            if let existing = type(at: folder) {
                guard existing == .typeDirectory else { throw CocoaError(.fileWriteInvalidFileName) }
            } else {
                try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        }
        let missing = try names.filter { name in
            guard let existing = type(at: folder.appendingPathComponent(name)) else { return true }
            guard existing == .typeRegular else { throw CocoaError(.fileWriteInvalidFileName) }
            return false
        }
        guard !missing.isEmpty else { return folder }
        guard let source = resources?.appendingPathComponent("tab-groups-extension") else { throw CocoaError(.fileNoSuchFile) }
        let staging = folder.appendingPathComponent(".setup-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        for name in names {
            let bundled = source.appendingPathComponent(name), staged = staging.appendingPathComponent(name)
            guard type(at: bundled) == .typeRegular else { throw CocoaError(.fileNoSuchFile) }
            if missing.contains(name) {
                try manager.copyItem(at: bundled, to: staged)
                try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: staged.path)
            } else if !manager.contentsEqual(atPath: bundled.path, andPath: folder.appendingPathComponent(name).path) {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        for name in missing {
            try manager.linkItem(at: staging.appendingPathComponent(name), to: folder.appendingPathComponent(name))
        }
        return folder
    }
}

@MainActor
final class PermissionRequester {
    enum Permission: CaseIterable, Hashable, Identifiable {
        case accessibility
        case screenRecording
        case inputMonitoring
        case eventPosting
        case automation

        var id: Self { self }

        var title: String {
            switch self {
            case .accessibility: "Accessibility"
            case .screenRecording: "Screen Recording"
            case .inputMonitoring: "Input Monitoring"
            case .eventPosting: "Event Posting"
            case .automation: "App Automation"
            }
        }

        var settingsPane: String {
            switch self {
            case .accessibility, .eventPosting: "Privacy_Accessibility"
            case .screenRecording: "Privacy_ScreenCapture"
            case .inputMonitoring: "Privacy_ListenEvent"
            case .automation: "Privacy_Automation"
            }
        }
    }

    enum Status: Equatable {
        case granted
        case notGranted
        case perApp
    }

    struct Snapshot: Equatable {
        let accessibility: Status
        let screenRecording: Status
        let inputMonitoring: Status
        let eventPosting: Status
        let automation: Status

        var requiredRemainingCount: Int {
            [accessibility, screenRecording].filter { $0 != .granted }.count
        }

        var requiredPermissionsGranted: Bool {
            accessibility == .granted && screenRecording == .granted
        }

        var grantedCount: Int {
            [accessibility, screenRecording, inputMonitoring, eventPosting]
                .filter { $0 == .granted }
                .count
        }

        func status(for permission: Permission) -> Status {
            switch permission {
            case .accessibility: accessibility
            case .screenRecording: screenRecording
            case .inputMonitoring: inputMonitoring
            case .eventPosting: eventPosting
            case .automation: automation
            }
        }
    }

    static let shared = PermissionRequester()

    private init() {}

    static func snapshot() -> Snapshot {
        Snapshot(
            accessibility: AXIsProcessTrusted() ? .granted : .notGranted,
            screenRecording: CGPreflightScreenCaptureAccess() ? .granted : .notGranted,
            inputMonitoring: CGPreflightListenEventAccess() ? .granted : .notGranted,
            eventPosting: CGPreflightPostEventAccess() ? .granted : .notGranted,
            automation: .perApp)
    }

    @discardableResult
    func request(_ permission: Permission) -> Bool {
        guard !Self.isTestHarness else { return false }
        switch permission {
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            startScreenRecordingRegistrationProbe()
        case .inputMonitoring:
            requestInputMonitoring()
        case .eventPosting:
            _ = CGRequestPostEventAccess()
        case .automation:
            break
        }

        // Brief pause lets tccd persist the newly-registered app entry before System Settings renders the pane.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            _ = self.openSettings(for: permission)
        }
        return true
    }

    @discardableResult
    func openSettings(for permission: Permission) -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(permission.settingsPane)") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    func openFullDiskAccess() async -> Bool {
        guard !Self.isTestHarness,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        else { return false }
        revealAppInFinder()
        // Let Finder select this exact build before Settings takes focus.
        try? await Task.sleep(for: .milliseconds(300))
        return NSWorkspace.shared.open(url)
    }

    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func openChromeTabGroupsSetup() async -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser, resources = Bundle.main.resourceURL
        let folder: URL
        do {
            folder = try await Task.detached(priority: .userInitiated) {
                try TabGroupsExtensionStatus.prepareFolder(home: home, resources: resources)
            }.value
        } catch {
            return "Couldn’t prepare the tab-groups-extension folder. Check that Mac Control Lanes is installed and that you can write to its data folder."
        }
        let workspace = NSWorkspace.shared
        workspace.activateFileViewerSelecting([folder])
        guard let chrome = workspace.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            return "The extension folder is highlighted in Finder. Install Google Chrome, then choose Set Up again."
        }
        do {
            _ = try await workspace.open([URL(string: "chrome://extensions")!], withApplicationAt: chrome, configuration: .init())
            return "In Chrome's Extensions tab, turn on Developer mode (top right), click Load unpacked, and pick the highlighted tab-groups-extension folder."
        } catch {
            return "In Chrome's Extensions tab, turn on Developer mode (top right), click Load unpacked, and pick the highlighted tab-groups-extension folder."
        }
    }

    func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return }

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "sleep 0.6 && /usr/bin/open --env MCL_SHOW_PERMISSIONS=1 \"$1\"", "--", bundleURL.path]
        try? helper.run()
        NSApp.terminate(nil)
    }

    private func requestInputMonitoring() {
        // Trigger all public macOS HID/listen registration paths so tccd adds the app to Input Monitoring.
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        _ = CGRequestListenEventAccess()

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Keyboard,
            ],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)
        let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if opened == kIOReturnSuccess {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        let keyDownMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: keyDownMask,
            callback: { _, _, event, _ in Unmanaged.passUnretained(event) },
            userInfo: nil)
        {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }

    private static var isTestHarness: Bool {
        let env = ProcessInfo.processInfo.environment
        if CommandLine.arguments.contains("--self-test") || env["XCTestConfigurationFilePath"] != nil { return true }
        guard let state = env["MCL_STATE_DIR"] else { return false }
        // A side-by-side app can declare its own state directory in the signed
        // bundle. External overrides still suppress prompts in test launches.
        let launch = Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String]
        return launch?["MCL_STATE_DIR"] != state
    }

    private func startScreenRecordingRegistrationProbe() {
        let probe = Task.detached { _ = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }  // result stays off the main actor
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            probe.cancel()
        }
    }
}
