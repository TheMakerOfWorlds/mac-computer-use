import Foundation
import MCLContracts
import MCLDesktopObserve
import Synchronization
import Testing

@testable import MCLDesktopInput

@Suite @MainActor struct MCLDesktopInputTests {
    func first(_ value: JSONValue?) -> JSONValue? { value?["steps"]?.arrayValue?.first }

    @Test func notesSelectedTextVerifiesOriginalNoteAndUTF16Caret() async throws {
        let fixture = Fixture()
        let result = await fixture.act(fixture.args())
        #expect(first(result)?["outcome"] == .string("verified_effect"))
        #expect(first(result)?["tier"] == .int(1))
        #expect(fixture.driver.source == "Aé!Z")
        #expect(fixture.driver.routes == [.selectedText])
        #expect(fixture.driver.caret.location == 3)
        let changed = Fixture()
        changed.driver.afterWrite = { changed.driver.documentChanged = true }
        #expect(first(await changed.act(changed.args()))?["outcome"] == .string("dispatched_unverified"))
    }

    @Test(arguments: ["com.microsoft.VSCode", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "com.anthropic.claudefordesktop"])
    func actEnablesAXOncePerProcessAndInvalidatesOnRestart(_ bundleID: String) async throws {
        let startMicros = Mutex<UInt64>(32)
        let applied = Mutex<[pid_t]>([])
        let enabler = ProcessAXEnabler(
            isTrusted: { true },
            startTime: { pid in pid == 5 ? startMicros.withLock { $0 } : nil },
            applyAttributes: { pid in
                applied.withLock { $0.append(pid) }
                return (manual: true, enhanced: true)
            },
            isEligible: { _ in true }
        )
        let fixture = Fixture(bundle: bundleID, axEnabler: enabler)
        #expect(first(await fixture.act(fixture.args(id: "req-1")))?["outcome"] == .string("verified_effect"))
        #expect(applied.withLock { $0 } == [5])
        // Subsequent act on the same running process hits the per-PID cache.
        #expect(first(await fixture.act(fixture.args(fixture.press, id: "req-2")))?["outcome"] == .string("verified_effect"))
        #expect(applied.withLock { $0 } == [5])
        // After a process restart (new start time on same PID), AX is re-enabled.
        startMicros.withLock { $0 = 99 }
        #expect(first(await fixture.act(fixture.args(fixture.press, id: "req-3")))?["outcome"] == .string("verified_effect"))
        #expect(applied.withLock { $0 } == [5, 5])
    }
    @Test func lyingValueAndTimeoutNeverFallThroughOrReplay() async {
        for timeOut in [false, true] {
            let fixture = Fixture(bundle: "org.test.Plain")
            fixture.driver.selectedText = false
            fixture.driver.lie = true
            fixture.driver.timeout = timeOut
            let args = fixture.args()
            let firstRun = await fixture.act(args)
            let replay = await fixture.act(args)
            #expect(firstRun == replay)
            #expect(first(firstRun)?["outcome"] == .string("dispatched_unverified"))
            #expect(fixture.driver.routes == [.plainValue])
            #expect(fixture.driver.prepared == [.accessibility])
            var newID = args
            newID["requestID"] = .string("different-attempt")
            #expect(first(await fixture.act(newID))?["reason"] == .string("stale_ref"))
            #expect(fixture.driver.wrote.count == 1)
        }
        #expect(
            TextWriteRoute.choose(
                selectedSettable: false, wholeSelection: true, replaceAll: true, plainValueAvailable: true, notes: true)
                == nil)
    }
    @Test func identicalConcurrentRequestsDispatchOnceAndRejectPayloadChange() async {
        let fixture = Fixture()
        let args = fixture.args()
        let ctx = fixture.context()
        let service = fixture.service
        async let original = service.executeAct(arguments: args, context: ctx)
        async let duplicate = service.executeAct(arguments: args, context: ctx)
        let pair = await (original, duplicate)
        #expect(pair.0 == pair.1)
        #expect(fixture.driver.wrote.count == 1)
        #expect(await fixture.act(fixture.args(fixture.press))?["error"] == .string("invalid_request"))
    }
    @Test func predispatchRefusalsAndUpfrontValidation() async {
        for (code, condition) in [("wrong_window_focused", 0), ("secure_text_field", 1), ("session_locked", 2)] {
            let fixture = Fixture()
            fixture.driver.wrongWindow = condition == 0
            fixture.driver.secure = condition == 1
            fixture.driver.locked = condition == 2
            let step = first(await fixture.act(fixture.args()))
            #expect(step?["outcome"] == .string("refused_before_dispatch"))
            #expect(step?["reason"] == .string(code))
            #expect(fixture.driver.wrote.isEmpty)
        }
        let fixture = Fixture()
        let bad: JSONValue = .object(["op": .string("type"), "text": .string("x"), "window": .string("other")])
        for steps in [
            JSONValue.array([]), .array(Array(repeating: fixture.press, count: 9)), .array([fixture.press, bad]),
        ] {
            #expect(await fixture.act(fixture.args(steps))?["error"] == .string("invalid_request"))
        }
        #expect(fixture.driver.wrote.isEmpty)
    }
    @Test func foregroundNeedsIdleGrantAndProvenMiss() async throws {
        let fixture = Fixture()
        fixture.driver.tier = .controlledForeground
        #expect(
            first(await fixture.act(fixture.args(fixture.press), fixture.context(foreground: false)))?["reason"]
                == .string("foreground_disallowed"))
        #expect(
            first(await fixture.act(fixture.args(fixture.press, id: "no")))?["reason"] == .string("needs_foreground"))
        var args = fixture.args(fixture.press, id: "yes")
        args["foregroundGrant"] = .string(try await fixture.grant(args))
        let valid = first(await fixture.act(args))
        #expect(valid?["tier"] == .int(3))
        #expect(valid?["interference"] == .string("expected_foreground"))
        #expect(fixture.driver.prepared.suffix(3) == [.accessibility, .pidQuartz, .controlledForeground])
        #expect(fixture.driver.activations == 1)
        args["requestID"] = .string("spent")
        #expect(first(await fixture.act(args))?["reason"] == .string("needs_foreground"))
        args["requestID"] = .string("second")
        args["foregroundGrant"] = .string(try await fixture.grant(args))
        fixture.time.human()
        #expect(first(await fixture.act(args))?["tier"] == .int(3))
        #expect(fixture.driver.activations == 2)
    }

    @Test func implicitForegroundSupportsBatchesAndStrictVeto() async throws {
        let fixture = Fixture(tiers: [.controlledForeground], implicitForeground: true)
        fixture.driver.tier = .controlledForeground
        let result = await fixture.act(fixture.args(.array([fixture.press, fixture.press])))
        #expect(result?["overallOutcome"] == .string("verified_effect"))
        #expect(result?["steps"]?.arrayValue?.compactMap { $0["tier"]?.intValue } == [3, 3])

        let denied = await fixture.act(fixture.args(fixture.press, id: "denied"), fixture.context(foreground: false))
        #expect(first(denied)?["reason"] == .string("foreground_disallowed"))
    }

    @Test func implicitManageForegroundNeedsNoOutOfBandGrant() async throws {
        let fixture = Fixture(implicitForeground: true)
        let context = fixture.context(foreground: true, clipboard: true)
        let result = await fixture.manage([
            "op": .string("clipboard.write"), "text": .string("safe"), "requestID": .string("implicit-clip")
        ], context)
        #expect(result?["overallOutcome"] == .string("verified_effect"))
        #expect(fixture.driver.managementWrites == 1)
    }
    @Test func grantCannotChangeLanePayloadOrBypassWorkingAX() async throws {
        let fixture = Fixture()
        var args = fixture.args(fixture.press)
        args["foregroundGrant"] = .string(try await fixture.grant(args))
        #expect(first(await fixture.act(args))?["tier"] == .int(1))
        #expect(fixture.driver.activations == 0)
        fixture.driver.tier = .controlledForeground
        args["requestID"] = .string("lane")
        #expect(
            first(await fixture.act(args, fixture.context(lane: "other")))?["reason"] == .string("needs_foreground"))
        args["requestID"] = .string("digest")
        args["steps"] = .object(["op": .string("press"), "chord": .string("right")])
        #expect(first(await fixture.act(args))?["reason"] == .string("needs_foreground"))
        #expect(fixture.driver.activations == 0)
    }
    @Test func humanInterventionAfterActivationSendsNoKeyAndDoesNotReplay() async throws {
        let fixture = Fixture()
        fixture.driver.tier = .controlledForeground
        fixture.driver.afterActivation = { fixture.time.human() }
        var args = fixture.args(fixture.press)
        args["foregroundGrant"] = .string(try await fixture.grant(args))
        let result = await fixture.act(args)
        let step = first(result)
        #expect(step?["outcome"] == .string("verified_effect"))
        #expect(await fixture.act(args) == result)
        #expect(fixture.driver.activations == 1)
        #expect(fixture.driver.wrote == [.controlledForeground])
    }
    @Test func batchStopsAtSecondStepOnFocusLoss() async {
        let fixture = Fixture()
        fixture.driver.changeAfterFirst = true
        let result = await fixture.act(fixture.args(.array([fixture.press, fixture.press, fixture.press])))
        #expect(result?["done"] == .int(1))
        #expect(result?["skipped"] == .int(2))
        #expect(result?["steps"]?.arrayValue?.count == 2)
        #expect(result?["steps"]?.arrayValue?.last?["reason"] == .string("wrong_window_focused"))
        #expect(fixture.driver.wrote.count == 1)
    }
    @Test func manageFiltersSharedResourcesAndNeverEchoesWrittenText() async throws {
        let fixture = Fixture()
        let opted = fixture.context(clipboard: true)
        #expect(
            await fixture.manage([
                "op": .string("app.launch"), "app": .string("com.example.app"), "foreground": .bool(true),
            ])?["error"] == .string("invalid_request"))
        #expect(await fixture.manage(["op": .string("clipboard.read")])?["error"] == .string("permission_denied"))
        #expect(
            await fixture.manage(
                ["op": .string("clipboard.read")], fixture.context(foreground: false, clipboard: true))?["result"]
                == .string("mock"))
        #expect(fixture.driver.managementReads == 1)
        #expect(await fixture.manage(["op": .string("clipboard.read")], opted)?["result"] == .string("mock"))
        #expect(fixture.driver.managementReads == 2)
        let args: InputArguments = [
            "op": .string("clipboard.write"), "text": .string("never echo this"), "requestID": .string("clip"),
        ]
        #expect(await fixture.manage(args)?["error"] == .string("permission_denied"))
        let result = await fixture.manage(args, opted)
        #expect(result?["overallOutcome"] == .string("verified_effect"))
        #expect(!String(describing: result).contains("never echo this"))
        #expect(await fixture.manage(args, opted) == result)
        #expect(fixture.driver.managementWrites == 1)
    }
    @Test func firstVerificationAfterPartialObservationSamplesUntilTwoWitnessesAgree() async {
        let fixture = Fixture()
        let ctx = fixture.context()
        let service = fixture.service
        await service.recordIncompleteObservation(window: "win", context: ctx)
        let args: InputArguments = ["window": .string("win"), "expect": .object(["windowExists": .bool(true)])]
        fixture.driver.samples = [.satisfied("a"), .unsatisfied, .satisfied("a"), .satisfied("b"), .satisfied("b")]
        #expect(
            await service.executeVerifyState(arguments: args, context: ctx).structuredContent?["state"]
                == .string("satisfied"))
        #expect(fixture.driver.sampled == 5)
    }
    @Test func recognizesStandardDocumentSheetsButNotAuthorizationSheets() {
        for title in ["Save", "Open", "Print"] {
            #expect(LiveMacOSInputDriver.isDocumentSheet(role: "AXSheet", identifier: nil, defaultButton: title, title: title))
        }
        #expect(LiveMacOSInputDriver.isDocumentSheet(role: "AXSheet", identifier: "NSOpenPanel", defaultButton: nil, title: nil))
        #expect(!LiveMacOSInputDriver.isDocumentSheet(role: "AXSheet", identifier: nil, defaultButton: "Allow", title: "Authorization"))
    }
    @Test func launchAndReopenDoNotRequestFocusOrAnInteractivePrompt() {
        let config = LiveMacOSInputDriver.backgroundLaunchConfiguration()
        #expect(!config.activates && !config.createsNewApplicationInstance && !config.promptsUserIfNeeded)
    }
    @Test func idleWaitResumeIsScopedNewActivityRequiredAndLockFree() async throws {
        let fixture = Fixture()
        let ctx = fixture.context()
        let service = fixture.service
        let held = try await fixture.leases.acquire(
            fixture.driver.target, context: ctx, exclusive: false, digest: "held", token: nil)
        let args: InputArguments = [
            "timeoutSec": .int(500), "until": .object(["kind": .string("idle"), "idleSec": .int(2)]),
        ]
        let first = await service.executeWaitForUser(arguments: args, context: ctx).structuredContent
        #expect(first?["status"] == .string("still_waiting"))
        #expect(first?["elapsedSec"] == .int(300))
        let resume: InputArguments = ["resume": try #require(first?["resume"])]
        #expect(
            await service.executeWaitForUser(arguments: resume, context: fixture.context(lane: "other"))
                .structuredContent?["error"] == .string("stale_ref"))
        fixture.time.human()
        let resumed = await service.executeWaitForUser(arguments: resume, context: ctx).structuredContent
        #expect(resumed?["status"] == .string("completed"))
        #expect(resumed?["elapsedSec"] == .int(302))
        await fixture.leases.release(held)
        #expect(
            await service.executeWaitForUser(arguments: resume, context: ctx).structuredContent?["error"]
                == .string("stale_ref"))
    }
    @Test func journalRecoveryNeverDispatchesPendingIntent() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ledger")
        let key = RequestLedger.Key(clientID: "owner", requestID: "job")
        let ledger = try RequestLedger(journal: file)
        _ = try await ledger.admit(key, digest: "intent")
        let pending = ActionBatchReceipt(
            requestID: "job", targetHandle: "w", baseReceipt: "r", overallOutcome: .dispatchedUnverified, steps: [])
        try await ledger.markPossible(key, pending: pending)
        let recovered = try RequestLedger(journal: file)
        guard case .replay(let receipt) = try await recovered.admit(key, digest: "intent") else {
            Issue.record("unexpected readmission")
            return
        }
        #expect(receipt == pending)
    }
    @Test func spliceRejectsSurrogateSplitAndAmbiguousText() throws {
        #expect(throws: MCLError.self) {
            try TextSplice(source: "😀", range: NSRange(location: 1, length: 0), insertion: "x")
        }
        #expect(throws: MCLError.self) { try TextSplice.selection(source: "ab ab", fields: ["text": .string("ab")]) }
        #expect(
            try TextSplice.selection(
                source: "ab ab", fields: ["text": .string("ab"), "prefix": .string(" "), "edge": .string("after")]
            ).location == 5)
    }

    @Test func leasesSerializeSiblingsAndFenceExpiredTargetGenerations() async throws {
        let fixture = Fixture()
        let manager = fixture.leases
        let target = fixture.driver.target
        let ctx = fixture.context()
        let sibling = InputTarget(handle: "other", generation: 7, process: target.process, windowID: 55)
        let shared = try await manager.acquire(target, context: ctx, exclusive: false, digest: "one", token: nil)
        await #expect(throws: MCLError.self) {
            try await manager.acquire(sibling, context: ctx, exclusive: false, digest: "two", token: nil)
        }
        let another = InputTarget(
            handle: "different", generation: 9, process: .init(pid: 99, startTimeMicros: 9, bundleID: "example.other"),
            windowID: 96)
        let second = try await manager.acquire(another, context: ctx, exclusive: false, digest: "two", token: nil)
        let token = try await manager.issueGrant(context: ctx, target: target, intentDigest: "one")
        await #expect(throws: MCLError.self) {
            try await manager.acquire(target, context: ctx, exclusive: true, digest: "one", token: token)
        }
        await manager.release(second)
        await manager.release(shared)
        let recycled = InputTarget(
            handle: target.handle, generation: target.generation + 1, process: target.process, windowID: target.windowID
        )
        await #expect(throws: MCLError.self) {
            try await manager.acquire(recycled, context: ctx, exclusive: true, digest: "one", token: token)
        }
        let expired = try await manager.issueGrant(
            context: ctx, target: target, intentDigest: "one", lifetime: .nanoseconds(1))
        await #expect(throws: MCLError.self) {
            try await manager.acquire(target, context: ctx, exclusive: true, digest: "one", token: expired)
        }
    }

    @Test func spaceInventoryProjectsOpaqueScopedHandlesWithoutWindowServer() throws {
        let spaces = NativeSpaceInventory()
        let fixture = Fixture()
        let displays: [[String: Any]] = [
            ["Current Space": ["ManagedSpaceID": UInt64(94)], "Spaces": [["ManagedSpaceID": UInt64(94)]]]
        ]
        let original = try spaces.project(displays: displays, scope: InputScope(fixture.context()))
        #expect(original == (try spaces.project(displays: displays, scope: InputScope(fixture.context()))))
        #expect(original != (try spaces.project(displays: displays, scope: InputScope(fixture.context(lane: "other")))))
        #expect(original.arrayValue?.first?["current"] == .bool(true))
        #expect(original.arrayValue?.first?["space"]?.stringValue.map { CompactHandle.isValid($0, prefix: "s") } == true)
    }

    @Test func compactReadSummariesAvoidHandleNoise() {
        let apps: JSONValue = .array([
            .object(["app": .string("a1"), "bundleId": .string("com.example.Editor"), "name": .string("Editor")]),
            .object(["app": .string("a2"), "bundleId": .string("com.example.Editor"), "name": .string("Editor 2")]),
            .object(["app": .string("a3"), "bundleId": .string("com.example.Mail"), "name": .string("Mail")])
        ])
        #expect(DesktopInputService.formatReadSummary(op: "app.list", value: apps) ==
            "a1 com.example.Editor \"Editor\"\na2 com.example.Editor \"Editor 2\"\ncom.example.Mail \"Mail\"")
        let spaces: JSONValue = .array([
            .object(["space": .string("s1"), "display": .int(0), "current": .bool(true)]),
            .object(["space": .string("s2"), "display": .int(0), "current": .bool(false)]),
            .object(["space": .string("s3"), "display": .int(1), "current": .bool(false)])
        ])
        #expect(DesktopInputService.formatReadSummary(op: "space.list", value: spaces) == "s1* s2 | s3")
    }

    @MainActor @Test func appDiscoveryFiltersBeforeRenderingButCountsHiddenInstances() {
        let gui = ProcessIdentity(pid: 1, startTimeMicros: 1, bundleID: "com.example.Editor")
        let twin = ProcessIdentity(pid: 2, startTimeMicros: 1, bundleID: gui.bundleID)
        let palette = ProcessIdentity(pid: 3, startTimeMicros: 1, bundleID: "com.example.Palette")
        let ghost = ProcessIdentity(pid: 4, startTimeMicros: 1, bundleID: "com.apple.CursorUIViewService")
        let rows = [(gui, "Editor", true), (twin, "Helper", false), (palette, "Palette", false), (ghost, "Ghost", false)]
        let filtered = LiveMacOSInputDriver.appList(rows, all: false, useful: { $0 == palette }, token: { "a\($0.pid)" })
        #expect(filtered.arrayValue?.count == 2)
        #expect(DesktopInputService.formatReadSummary(op: "app.list", value: filtered) == "a1 com.example.Editor \"Editor\"\ncom.example.Palette \"Palette\"")
        let full = LiveMacOSInputDriver.appList(rows, all: true, useful: { _ in false }, token: { "a\($0.pid)" })
        #expect(full.arrayValue?.count == 4 && DesktopInputService.formatReadSummary(op: "app.list", value: full).contains("CursorUIViewService"))
    }

    @Test func inputActionAcceptsPressKeyAlias() throws {
        let action = try InputAction(.object(["op": .string("press"), "key": .string("Tab")]))
        #expect(action.fields["chord"] == .string("Tab") && action.fields["key"] == nil)
        let alias = try InputDigest.intent(tool: "act", arguments: ["steps": .object(["op": .string("press"), "key": .string("Tab")])])
        #expect(try InputDigest.intent(tool: "act", arguments: ["steps": .object(action.fields)]) == alias)
    }

    @Test func explicitWaitSignalsAndUncertainSignalsNeverProveSuccess() async {
        let fixture = Fixture()
        let service = fixture.service
        let ctx = fixture.context()
        for until: InputArguments in [
            ["kind": .string("window_closed"), "window": .string("win")],
            ["kind": .string("app_frontmost"), "bundleId": .string("example.app")],
            ["kind": .string("permission_granted"), "permission": .string("accessibility")],
        ] {
            let args: InputArguments = ["until": .object(until), "timeoutSec": .int(1)]
            fixture.driver.signalValue = nil
            #expect(
                await service.executeWaitForUser(arguments: args, context: ctx).structuredContent?["status"]
                    == .string("timeout"))
            fixture.driver.signalValue = true
            #expect(
                await service.executeWaitForUser(arguments: args, context: ctx).structuredContent?["status"]
                    == .string("completed"))
        }
        #expect(fixture.driver.wrote.isEmpty)
    }

    @Test func cancellationAfterSetterAndUnwitnessedQuartzAreUnverified() async {
        let fixture = Fixture()
        let args = fixture.args()
        let service = fixture.service
        let ctx = fixture.context()
        fixture.driver.afterWrite = { withUnsafeCurrentTask { $0?.cancel() } }
        let cancelled = await Task { await service.executeAct(arguments: args, context: ctx) }.value
        #expect(first(cancelled.structuredContent)?["outcome"] == .string("dispatched_unverified"))
        #expect(first(cancelled.structuredContent)?["reason"] == .string("cancelled"))
        #expect(await fixture.act(args) == cancelled.structuredContent)
        #expect(fixture.driver.wrote.count == 1)
        let quartz = Fixture()
        quartz.driver.tier = .pidQuartz
        quartz.driver.lie = true
        let result = first(await quartz.act(quartz.args(quartz.press)))
        #expect(result?["tier"] == .int(2))
        #expect(result?["outcome"] == .string("dispatched_unverified"))
        #expect(quartz.driver.activations == 0)
    }

    @Test func explicitForegroundSkipsBackgroundTiersWithoutGrant() async {
        let fixture = Fixture(implicitForeground: false)
        fixture.driver.acceptedTiers = [.accessibility, .pidQuartz, .controlledForeground]
        var args = fixture.args(.array([
            .object(["op": .string("click"), "at": .array([.int(10), .int(20)])]),
            fixture.press,
        ]), id: "fg-direct")
        args["foreground"] = .bool(true)
        let result = await fixture.act(args)
        #expect(result?["overallOutcome"] == .string("verified_effect"))
        #expect(result?["steps"]?.arrayValue?.compactMap { $0["tier"]?.intValue } == [3, 3])
        #expect(fixture.driver.prepared == [.controlledForeground, .controlledForeground])
        #expect(fixture.driver.wrote == [.controlledForeground, .controlledForeground])

        var bgArgs = fixture.args(fixture.press, id: "fg-false")
        bgArgs["foreground"] = .bool(false)
        let bgResult = await fixture.act(bgArgs)
        #expect(first(bgResult)?["tier"] == .int(1))

        var deniedArgs = fixture.args(fixture.press, id: "fg-denied")
        deniedArgs["foreground"] = .bool(true)
        #expect(first(await fixture.act(deniedArgs, fixture.context(foreground: false)))?["reason"] == .string("foreground_disallowed"))

        var badArgs = fixture.args(fixture.press, id: "fg-bad")
        badArgs["foreground"] = .string("true")
        #expect(await fixture.act(badArgs)?["error"] == .string("invalid_request"))
    }

    @Test func clickToFocusEscalatesToControlledForegroundAndReportsHonestFailure() async {
        // 1. AX focus fails -> escalates to controlledForeground and succeeds.
        let escalating = Fixture(bundle: "com.apple.Safari", implicitForeground: true)
        escalating.driver.textEntryRefs = ["web_input"]
        escalating.driver.customPrepare = { action, tier, check in
            guard action.intent == .click else { return nil }
            if tier == .accessibility {
                return PreparedInput(check: check) { _ in
                    escalating.driver.wrote.append(.accessibility)
                    return InputEffect(false, reason: "focus_elsewhere")
                }
            }
            if tier == .controlledForeground {
                return PreparedInput(check: check) { _ in
                    escalating.driver.activations += 1
                    escalating.driver.wrote.append(.controlledForeground)
                    return InputEffect(true, interference: .expectedForeground)
                }
            }
            return nil
        }
        let clickStep: JSONValue = .object(["op": .string("click"), "ref": .string("web_input")])
        let escalatedResult = await escalating.act(escalating.args(clickStep, id: "click-esc"))
        #expect(escalatedResult?["overallOutcome"] == .string("verified_effect"))
        #expect(first(escalatedResult)?["tier"] == .int(3))
        #expect(escalating.driver.wrote == [.accessibility, .controlledForeground])
        #expect(escalating.driver.activations == 1)

        // 2. Both AX and controlledForeground fail to move focus -> honest dispatched_unverified + observe.
        let failing = Fixture(bundle: "com.apple.Safari", implicitForeground: true)
        failing.driver.textEntryRefs = ["web_input"]
        failing.driver.customPrepare = { action, tier, check in
            guard action.intent == .click, tier == .accessibility || tier == .controlledForeground else { return nil }
            return PreparedInput(check: check) { _ in
                failing.driver.wrote.append(tier)
                return InputEffect(false, reason: "focus_elsewhere", interference: tier == .controlledForeground ? .expectedForeground : .noneObserved)
            }
        }
        let failedResult = await failing.act(failing.args(clickStep, id: "click-fail"))
        #expect(failedResult?["overallOutcome"] == .string("dispatched_unverified"))
        #expect(failedResult?["recommendedNext"] == .string("observe"))
        #expect(first(failedResult)?["reason"] == .string("focus_elsewhere"))
        #expect(failing.driver.wrote == [.accessibility, .controlledForeground])
    }

    @Test func typeReportsDispatchedUnverifiedWhenFocusIsElsewhere() async {
        // Batch: click text-entry ref, then type without ref -> verifies expectedFocusRef is passed and enforced.
        var seenExpectedRef: String?
        let failingBatch = Fixture(bundle: "com.apple.Safari", implicitForeground: true)
        failingBatch.driver.textEntryRefs = ["web_input"]
        failingBatch.driver.customPrepare = { action, tier, check in
            if action.intent == .click && tier == .accessibility {
                return PreparedInput(check: check) { _ in InputEffect(true) }
            }
            if action.intent == .type && tier == .accessibility {
                seenExpectedRef = action.expectedFocusRef
                return PreparedInput(check: check) { _ in InputEffect(false, reason: "focus_elsewhere") }
            }
            return nil
        }
        let batchSteps: JSONValue = .array([
            .object(["op": .string("click"), "ref": .string("web_input")]),
            .object(["op": .string("type"), "text": .string("hello")]),
        ])
        let batchResult = await failingBatch.act(failingBatch.args(batchSteps, id: "type-focus-lost"))
        #expect(seenExpectedRef == "web_input")
        #expect(batchResult?["overallOutcome"] == .string("dispatched_unverified"))
        #expect(batchResult?["recommendedNext"] == .string("observe"))
        #expect(batchResult?["steps"]?.arrayValue?.last?["reason"] == .string("focus_elsewhere"))

        // Type with explicit ref where focus cannot move even in foreground -> honest dispatched_unverified.
        let explicitRef = Fixture(bundle: "com.apple.Safari", implicitForeground: true)
        explicitRef.driver.textEntryRefs = ["web_input"]
        explicitRef.driver.customPrepare = { action, tier, check in
            guard action.intent == .type, tier == .accessibility || tier == .controlledForeground else { return nil }
            return PreparedInput(check: check) { _ in
                explicitRef.driver.wrote.append(tier)
                return InputEffect(false, reason: "focus_elsewhere", interference: tier == .controlledForeground ? .expectedForeground : .noneObserved)
            }
        }
        let typeWithRef: JSONValue = .object(["op": .string("type"), "ref": .string("web_input"), "text": .string("hello")])
        let refResult = await explicitRef.act(explicitRef.args(typeWithRef, id: "type-ref-fail"))
        #expect(refResult?["overallOutcome"] == .string("dispatched_unverified"))
        #expect(refResult?["recommendedNext"] == .string("observe"))
        #expect(first(refResult)?["reason"] == .string("focus_elsewhere"))
        #expect(explicitRef.driver.wrote == [.accessibility, .controlledForeground])
    }

    @Test func setValueFallsBackToForegroundWhenUnsupportedOrUnchanged() async {
        let step: JSONValue = .object(["op": .string("set_value"), "ref": .string("web_input"), "value": .string("hello")])

        // 1. AXValue unsupported (returns nil) -> falls back to controlledForeground.
        let unsupported = Fixture(bundle: "com.apple.Safari", implicitForeground: true)
        unsupported.driver.textEntryRefs = ["web_input"]
        unsupported.driver.customPrepare = { action, tier, check in
            guard action.intent == .setValue, tier == .controlledForeground else { return nil }
            return PreparedInput(check: check) { _ in
                unsupported.driver.wrote.append(.controlledForeground)
                return InputEffect(true, interference: .expectedForeground)
            }
        }
        let unsupportedResult = await unsupported.act(unsupported.args(step, id: "setval-unsupported"))
        #expect(unsupportedResult?["overallOutcome"] == .string("verified_effect"))
        #expect(first(unsupportedResult)?["tier"] == .int(3))
        #expect(unsupported.driver.wrote == [.controlledForeground])

        // 2. AXValue set returns value_unchanged -> escalates to controlledForeground and verifies.
        let unchanged = Fixture(bundle: "com.apple.Safari", implicitForeground: true)
        unchanged.driver.textEntryRefs = ["web_input"]
        unchanged.driver.customPrepare = { action, tier, check in
            guard action.intent == .setValue else { return nil }
            if tier == .accessibility {
                return PreparedInput(check: check) { _ in
                    unchanged.driver.wrote.append(.accessibility)
                    return InputEffect(false, reason: "value_unchanged")
                }
            }
            if tier == .controlledForeground {
                return PreparedInput(check: check) { _ in
                    unchanged.driver.wrote.append(.controlledForeground)
                    return InputEffect(true, interference: .expectedForeground)
                }
            }
            return nil
        }
        let unchangedResult = await unchanged.act(unchanged.args(step, id: "setval-unchanged"))
        #expect(unchangedResult?["overallOutcome"] == .string("verified_effect"))
        #expect(first(unchangedResult)?["tier"] == .int(3))
        #expect(unchanged.driver.wrote == [.accessibility, .controlledForeground])

        // 3. Foreground fallback also fails readback -> honest dispatched_unverified + observe.
        let failed = Fixture(bundle: "com.apple.Safari", implicitForeground: true)
        failed.driver.textEntryRefs = ["web_input"]
        failed.driver.customPrepare = { action, tier, check in
            guard action.intent == .setValue, tier == .accessibility || tier == .controlledForeground else { return nil }
            return PreparedInput(check: check) { _ in
                failed.driver.wrote.append(tier)
                return InputEffect(false, reason: tier == .accessibility ? "value_unchanged" : "readback_timeout",
                    interference: tier == .controlledForeground ? .expectedForeground : .noneObserved)
            }
        }
        let failedResult = await failed.act(failed.args(step, id: "setval-fail"))
        #expect(failedResult?["overallOutcome"] == .string("dispatched_unverified"))
        #expect(failedResult?["recommendedNext"] == .string("observe"))
        #expect(first(failedResult)?["reason"] == .string("readback_timeout"))
    }
}
