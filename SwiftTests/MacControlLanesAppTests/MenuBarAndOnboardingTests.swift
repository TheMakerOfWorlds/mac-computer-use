import AppKit
import Foundation
import MCLContracts
import ServiceManagement
import Testing
@testable import MacControlLanesApp

@Suite("Menu bar login item & permissions window")
struct MenuBarAndOnboardingTests {
    @MainActor
    @Test func enablesLoginItemWhenBundledPlistExistsEvenBeforeFirstBTMRegistration() {
        // Fresh macOS installs return .notFound before the first SMAppService.register() call.
        #expect(MenuBarController.isLoginItemAvailable(status: .notFound, plistExists: true))
        #expect(!MenuBarController.isLoginItemAvailable(status: .notFound, plistExists: false))
        #expect(MenuBarController.isLoginItemAvailable(status: .notRegistered, plistExists: false))
        #expect(MenuBarController.isLoginItemAvailable(status: .enabled, plistExists: false))
        #expect(MenuBarController.isLoginItemAvailable(status: .requiresApproval, plistExists: false))

        #expect(MenuBarController.shouldRegisterLoginItem(for: .notFound))
        #expect(MenuBarController.shouldRegisterLoginItem(for: .notRegistered))
        #expect(!MenuBarController.shouldRegisterLoginItem(for: .enabled))
        #expect(!MenuBarController.shouldRegisterLoginItem(for: .requiresApproval))

        // Start at Login is on by default once; after that the user's choice stands.
        #expect(MenuBarController.shouldApplyLoginDefault(alreadyApplied: false, status: .notFound, plistExists: true))
        #expect(MenuBarController.shouldApplyLoginDefault(alreadyApplied: false, status: .notRegistered, plistExists: true))
        #expect(!MenuBarController.shouldApplyLoginDefault(alreadyApplied: true, status: .notRegistered, plistExists: true))
        #expect(!MenuBarController.shouldApplyLoginDefault(alreadyApplied: false, status: .notFound, plistExists: false))
        #expect(!MenuBarController.shouldApplyLoginDefault(alreadyApplied: false, status: .enabled, plistExists: true))
        #expect(!MenuBarController.shouldApplyLoginDefault(alreadyApplied: false, status: .requiresApproval, plistExists: true))

        let bundleURL = URL(fileURLWithPath: "/Applications/MacControlLanes.app", isDirectory: true)
        #expect(
            MenuBarController.loginPlistURL(bundleURL: bundleURL, bundleID: MCLConstants.defaultBundleID).path
                == "/Applications/MacControlLanes.app/Contents/Library/LaunchAgents/com.mac-control-lanes.app.login.plist")
    }

    @Test func archiveStatusesMatchWorkerResults() {
        #expect(ArchiveAccess(rawValue: "Readable")?.label == "Connected")
        #expect(ArchiveAccess(rawValue: "Denied")?.label == "Access needed")
        #expect(ArchiveAccess(rawValue: "Missing")?.label == "No local data")
        #expect(ArchiveAccess(rawValue: "Unsupported") != .connected)
        #expect(ArchiveAccess(rawValue: "Unavailable") != .connected)
    }

    @MainActor
    @Test func permissionsWindowUsesOpaqueNativeTitlebarAndClosesCleanly() throws {
        let controller = PermissionsWindowController()
        let window = try #require(controller.windowIfLoaded)

        #expect(window.isOpaque)
        #expect(!window.titlebarAppearsTransparent)
        #expect(window.titleVisibility == .visible)
        #expect(window.backgroundColor == .windowBackgroundColor)
        #expect(!window.isReleasedWhenClosed)
        #expect(window.styleMask.contains(.titled))
        #expect(window.styleMask.contains(.closable))
        #expect(window.standardWindowButton(.closeButton)?.isEnabled == true)
        #expect(window.contentLayoutRect.size == PermissionsWindowController.contentSize)
        #expect(controller.windowShouldClose(window))

        // Verify direct close and Escape dismissal without leaving a visible window on screen.
        window.orderOut(nil)
        controller.closeWindow()
        #expect(!window.isVisible)

        window.cancelOperation(nil)
        #expect(!window.isVisible)
    }
}
