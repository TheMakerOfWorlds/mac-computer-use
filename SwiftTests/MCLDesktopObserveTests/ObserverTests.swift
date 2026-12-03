import CoreGraphics
import MCLContracts
import Synchronization
import Testing
@testable import MCLDesktopObserve

@Suite struct MCLDesktopObserveTests {
    @Test(arguments: ["Password reset checklist", "Authentication", "Authorization", "Credential inventory", "Secure backups"])
    func ordinaryDocumentTitlesDoNotHideControlsOrPixels(_ title: String) async throws {
        let backend = FixtureBackend(FixtureTree([0: TreeRow(role: "AXWindow", title: title, children: [1]),
                                                 1: TreeRow(role: "AXButton", title: "Save")]))
        backend.state.withLock { $0.rows = [fixtureWindow(title: title)] }
        let service = backend.service(), handle = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        let result = try await service.observeWindow(windowHandle: handle, includeImage: true, context: fixtureContext)
        #expect(!result.isError && result.structuredContent?["imageOmission"] == nil)
        #expect(backend.tree.detailReads.withLock { $0.contains(1) })
        #expect(backend.state.withLock { $0.captureCalls } == 1)
    }

    @Test func sessionTransitionsGateAllContentButNeverStatus() async throws {
        let backend = FixtureBackend(), service = backend.service()
        let handle = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        let inventoryCalls = backend.state.withLock { $0.inventoryCalls }
        let cases: [(SessionEvidence?, GUISessionState, MCLErrorCode)] = [
            (SessionEvidence(locked: true, onConsole: false, loginDone: false), .locked, .sessionLocked),
            (SessionEvidence(onConsole: false, loginDone: true), .inactive, .sessionInactive),
            (SessionEvidence(onConsole: true, loginDone: false), .inactive, .sessionInactive),
            (SessionEvidence(onConsole: true, loginDone: nil), .unknown, .sessionUnknown), (nil, .unknown, .sessionUnknown)
        ]
        for (evidence, state, code) in cases {
            backend.state.withLock { $0.evidence = evidence }
            #expect(service.currentStatus().sessionState == state)
            #expect(service.currentStatus().permissions == fixtureGrants)
            await expectCode(code) { _ = try await service.listWindows(appBundleID: nil) }
            await expectCode(code) { _ = try await service.observeWindow(windowHandle: handle, includeImage: true, context: fixtureContext) }
        }
        #expect(backend.state.withLock { $0.inventoryCalls } == inventoryCalls)
        #expect(backend.state.withLock { $0.surfaces.isEmpty && $0.captureCalls == 0 })
        backend.state.withLock { $0.evidence = activeEvidence }
        #expect(service.currentStatus().sessionState == .active)
        await expectCode(.staleRef) { _ = try await service.observeWindow(windowHandle: handle, context: fixtureContext) }
    }

    @Test func handlesAreClientAndGenerationBound() async throws {
        let backend = FixtureBackend(), service = backend.service()
        let token = try #require(try await service.listWindows(appBundleID: "com.apple.Notes").first?.handle)
        #expect(CompactHandle.isValid(token, prefix: "w"))
        for context in [SessionContext(clientID: "other", laneID: "mac", laneKind: .desktop),
                        SessionContext(clientID: "owner", laneID: "mac", laneKind: .desktop, generation: 2)] {
            await expectCode(.staleRef) { _ = try await service.observeWindow(windowHandle: token, context: context) }
            let other = backend.service(context: context)
            #expect(try await other.listWindows(appBundleID: nil).first?.handle != token)
            await expectCode(.staleRef) { _ = try await other.observeWindow(windowHandle: token, context: context) }
        }
    }

    @Test func windowHandleSurvivesRenameAndDocumentChange() async throws {
        let backend = FixtureBackend(), service = backend.service()
        let token = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        backend.state.withLock { $0.rows = [fixtureWindow(title: "Renamed")] }
        let renamed = try #require(try await service.listWindows(appBundleID: nil).first)
        #expect(renamed.title == "Renamed" && renamed.handle == token)
        #expect(try await !service.observeWindow(windowHandle: token, context: fixtureContext).isError)
        backend.state.withLock { $0.rows = [fixtureWindow(title: "Renamed", document: "note:43")] }
        #expect(try await !service.observeWindow(windowHandle: token, context: fixtureContext).isError)
        backend.state.withLock { $0.rows = [fixtureWindow()] }
        #expect(try await service.listWindows(appBundleID: nil).first?.handle == token)
    }

    @Test func defaultWindowFilteringHidesGhostsButRetainsUsableWindowsAndAllShowsEverything() async throws {
        func row(_ id: UInt32, bundle: String, title: String, onScreen: Bool, minimized: Bool = false,
                 shelved: Bool = false, width: Double = 200, height: Double = 100, axRole: String? = nil) -> WindowDescriptor {
            WindowDescriptor(handle: "", windowID: id,
                process: ProcessIdentity(pid: Int32(id), startTimeMicros: UInt64(id), bundleID: bundle), title: title,
                bounds: RectValue(x: 10, y: 20, width: width, height: height), isMinimized: minimized,
                isOnScreen: onScreen, isShelved: shelved, discovery: .init(regularApp: bundle == "com.example.Editor", axWindow: axRole != nil, role: axRole, subrole: nil))
        }
        let backend = FixtureBackend()
        backend.state.withLock { $0.rows = [
            row(1, bundle: "com.example.Editor", title: "Document", onScreen: true),
            row(2, bundle: "com.example.Editor", title: "Save", onScreen: false),
            row(3, bundle: "com.example.Editor", title: "Palette", onScreen: true, width: 90, height: 24),
            row(4, bundle: "com.example.Editor", title: "Minimized", onScreen: false, minimized: true),
            row(5, bundle: "com.apple.CursorUIViewService", title: "Ghost", onScreen: false),
            row(6, bundle: "com.example.worker.xpc.service", title: "Ghost", onScreen: false),
            row(7, bundle: "com.example.Editor", title: "Shelved", onScreen: false, shelved: true),
            row(8, bundle: "com.apple.openAndSavePanelService", title: "", onScreen: false, axRole: "AXSheet"),
            row(9, bundle: "com.example.accessory", title: "", onScreen: false)
        ] }
        let service = backend.service()
        let full = try await service.listWindows(appBundleID: nil, all: true)
        let filtered = try await service.listWindows(appBundleID: nil)
        #expect(Set(filtered.map(\.windowID)) == Set([1, 2, 3, 4, 7, 8]))
        let relisted = try await service.listWindows(appBundleID: nil, all: true)
        #expect(full.count == 9 && relisted.map(\.handle) == full.map(\.handle))
    }

    @Test func pidReuseWindowGenerationAndDisappearanceRevokeHandles() async throws {
        for replacement in [[fixtureWindow(start: 9_007_199_254_740_993)], [fixtureWindow(generation: 2)], []] {
            let backend = FixtureBackend(), service = backend.service()
            let token = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
            backend.state.withLock { $0.rows = replacement }
            await expectCode(.staleRef) { _ = try await service.observeWindow(windowHandle: token, context: fixtureContext) }
            #expect(backend.state.withLock { $0.surfaces.isEmpty })
        }
    }

    @Test func fixtureObservationProjectsFindsAndDeduplicates() async throws {
        let backend = FixtureBackend(), service = backend.service()
        let token = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        let crop = RectValue(x: 10, y: 10, width: 30, height: 20)
        let result = try await service.observeWindow(windowHandle: token, includeImage: true, crop: crop, maxEdge: 30, context: fixtureContext)
        guard case let .text(text) = result.content.first else { Issue.record("Missing observation text"); return }
        #expect(!result.isError && result.content.count == 2 && text.hasSuffix("\nSave"))
        #expect(result.structuredContent?["coverage"] == .string("exact_ax"))
        #expect(result.structuredContent?["image"]?["width"] == .int(30))
        #expect(result.structuredContent?["image"]?["height"] == .int(20))
        #expect(result.structuredContent?["image"]?["dataBase64"] == nil)
        guard case let .image(bytes, mimeType) = result.content.last else { Issue.record("Missing fresh image block"); return }
        #expect(!bytes.isEmpty && mimeType.hasPrefix("image/"))
        #expect(result.structuredContent?["image"]?["mimeType"] == nil && result.structuredContent?["image"]?["sameImage"] == nil)
        let next = try await service.observeWindow(windowHandle: token, sinceReceipt: result.structuredContent?["receipt"]?.stringValue, includeImage: true, crop: crop, maxEdge: 30, context: fixtureContext)
        #expect(next.content.count == 1 && next.structuredContent?["image"]?["sameImage"] == .bool(true))
        #expect(next.structuredContent?["image"]?["mimeType"] == .string(mimeType))
        for field in ["imageID", "sha256", "width", "height", "scale", "cropOrigin"] {
            let original = try #require(result.structuredContent?["image"]?[field])
            #expect(next.structuredContent?["image"]?[field] == original)
        }
        #expect(next.structuredContent?["mode"] == .string("same"))
        for scope in [DesktopSurface.dialog, .menu] {
            let hits = try await service.observeWindow(windowHandle: token, surface: scope.rawValue, find: FindQuery(text: "Save"), includeImage: true, context: fixtureContext)
            #expect(hits.structuredContent?["receipt"]?.stringValue.map { CompactHandle.isValid($0, prefix: "r") } == true)
            #expect(hits.structuredContent?["imageOmission"] == .string("no_exact_surface_pixels"))
        }
        #expect(backend.state.withLock { $0.surfaces } == [.window, .window, .dialog, .menu])
    }

    @Test func noAXBridgeStillCapturesPixelsAndAXOnlyDoesNotCapture() async throws {
        let backend = FixtureBackend(), service = backend.service()
        let token = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        backend.state.withLock { $0.mapped = false }
        let pixels = try await service.observeWindow(windowHandle: token, includeImage: true, context: fixtureContext)
        #expect(pixels.structuredContent?["imageOmission"] == nil && pixels.content.count == 2)
        #expect(pixels.structuredContent?["complete"] == .bool(false))
        await expectCode(.windowTargetUnverified) { _ = try await service.observeWindow(windowHandle: token, surface: "dialog", context: fixtureContext) }
        backend.state.withLock { $0.mapped = true; $0.grants = PermissionSnapshot(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied) }
        let ax = try await service.observeWindow(windowHandle: token, context: fixtureContext)
        guard case let .text(text) = ax.content.first else { Issue.record("Missing observation text"); return }
        #expect(text.hasSuffix("\nSave"))
        #expect(backend.state.withLock { $0.captureCalls } == 1)
        backend.state.withLock { $0.grants = PermissionSnapshot(accessibility: .denied, screenRecording: .denied, eventSynthesis: .denied) }
        await expectCode(.permissionDenied) { _ = try await service.observeWindow(windowHandle: token, includeImage: true, context: fixtureContext) }
        #expect(backend.state.withLock { $0.captureCalls } == 1)
    }

    @Test func captureCannotReleaseContentAfterLockOrDocumentDrift() async throws {
        for lock in [true, false] {
            let backend = FixtureBackend(), projector = FixtureProjector(), service = backend.service(projector: projector)
            let token = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
            backend.state.withLock { $0.lockDuringCapture = lock; $0.replaceDocumentDuringCapture = !lock }
            await expectCode(lock ? .sessionLocked : .staleRef) { _ = try await service.observeWindow(windowHandle: token, includeImage: true, context: fixtureContext) }
            #expect(await projector.calls == 0)
        }
    }

    @Test func passwordFieldsDoNotWithholdPixels() async throws {
        let backend = FixtureBackend(FixtureTree([0: TreeRow(role: "AXSecureTextField", title: "Password", value: "••••")]))
        let service = backend.service()
        let token = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        let result = try await service.observeWindow(windowHandle: token, includeImage: true, context: fixtureContext)
        #expect(result.structuredContent?["imageOmission"] == nil)
        #expect(backend.state.withLock { $0.captureCalls } == 1)
    }

    @Test func windowReceiptDoesNotBecomeAMenuBaseline() async throws {
        let backend = FixtureBackend(), service = backend.service()
        let token = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        let first = try await service.observeWindow(windowHandle: token, context: fixtureContext)
        let menu = try await service.observeWindow(windowHandle: token, surface: "menu", sinceReceipt: first.structuredContent?["receipt"]?.stringValue, context: fixtureContext)
        #expect(menu.structuredContent?["mode"] == .string("full"))
    }

    @Test(arguments: ["com.microsoft.VSCode", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "com.anthropic.claudefordesktop"])
    func electronAppsEnableAXOncePerProcessAndInvalidateOnRestart(_ bundleID: String) async throws {
        let startMicros = Mutex<UInt64>(1_000_000)
        let applyCalls = Mutex<[pid_t]>([])
        let shouldSucceed = Mutex<Bool>(true)
        let enabler = ProcessAXEnabler(
            isTrusted: { true },
            startTime: { pid in pid == 42 ? startMicros.withLock { $0 } : nil },
            applyAttributes: { pid in
                applyCalls.withLock { $0.append(pid) }
                let ok = shouldSucceed.withLock { $0 }
                return (manual: ok, enhanced: ok)
            },
            isEligible: { _ in true }
        )
        let backend = FixtureBackend(FixtureTree([0: TreeRow(role: "AXWindow", title: "Electron", children: [1]),
                                                  1: TreeRow(role: "AXWebArea", title: "App")]))
        backend.state.withLock {
            $0.rows = [WindowDescriptor(handle: "", windowID: 99,
                                        process: ProcessIdentity(pid: 42, startTimeMicros: 1_000_000, bundleID: bundleID),
                                        title: "Electron", bounds: RectValue(x: 0, y: 0, width: 800, height: 600),
                                        documentID: "doc:1", generation: 1)]
        }
        let service = DesktopObserverService(
            context: fixtureContext,
            projector: FixtureProjector(),
            oracle: SessionOracle { backend.state.withLock { $0.evidence } },
            permissions: PermissionProbe { backend.state.withLock { $0.grants } },
            backend: backend,
            axEnabler: enabler
        )
        let token = try #require(try await service.listWindows(appBundleID: bundleID).first?.handle)
        _ = try await service.observeWindow(windowHandle: token, context: fixtureContext)
        #expect(applyCalls.withLock { $0 } == [42])
        // Second observe on the same running PID must use the cache.
        _ = try await service.observeWindow(windowHandle: token, context: fixtureContext)
        #expect(applyCalls.withLock { $0 } == [42])

        // Process restarts on the same PID with a new start time -> cache must invalidate and re-apply.
        startMicros.withLock { $0 = 2_000_000 }
        backend.state.withLock {
            $0.rows = [WindowDescriptor(handle: "", windowID: 99,
                                        process: ProcessIdentity(pid: 42, startTimeMicros: 2_000_000, bundleID: bundleID),
                                        title: "Electron", bounds: RectValue(x: 0, y: 0, width: 800, height: 600),
                                        documentID: "doc:2", generation: 2)]
        }
        let restartedToken = try #require(try await service.listWindows(appBundleID: bundleID).first?.handle)
        _ = try await service.observeWindow(windowHandle: restartedToken, context: fixtureContext)
        #expect(applyCalls.withLock { $0 } == [42, 42])

        // Failed enable is not cached, so a subsequent call retries.
        shouldSucceed.withLock { $0 = false }
        enabler.invalidate(pid: 42)
        let failed = enabler.ensureEnabled(pid: 42)
        #expect(!failed.enabled && !failed.cached)
        shouldSucceed.withLock { $0 = true }
        let retried = enabler.ensureEnabled(pid: 42)
        #expect(retried.enabled && !retried.cached && retried.manual && retried.enhanced)
        let cached = enabler.ensureEnabled(pid: 42)
        #expect(cached.enabled && cached.cached)
    }

    @Test func ordinaryAppsAreNeverForcedIntoEnhancedAccessibility() {
        let applyCalls = Mutex<Int>(0)
        let eligibilityChecks = Mutex<Int>(0)
        let enabler = ProcessAXEnabler(
            isTrusted: { true },
            startTime: { _ in 7 },
            applyAttributes: { _ in applyCalls.withLock { $0 += 1 }; return (manual: true, enhanced: true) },
            isEligible: { _ in eligibilityChecks.withLock { $0 += 1 }; return false }
        )
        let first = enabler.ensureEnabled(pid: 77)
        #expect(!first.enabled && !first.cached)
        let second = enabler.ensureEnabled(pid: 77)
        #expect(!second.enabled && second.cached)
        #expect(applyCalls.withLock { $0 } == 0)
        #expect(eligibilityChecks.withLock { $0 } == 1)
    }
}
