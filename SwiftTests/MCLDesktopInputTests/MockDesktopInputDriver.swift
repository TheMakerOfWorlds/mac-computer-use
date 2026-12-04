import Foundation
import MCLContracts
import MCLDesktopObserve
import Synchronization

@testable import MCLDesktopInput

struct MockRouter: AppRouterProtocol {
    var tiers: [DispatchTier] = [.accessibility, .pidQuartz, .controlledForeground]
    func route(bundleID: String, intent: DesktopIntent) -> AppRouteDecision {
        AppRouteDecision(bundleID: bundleID, intent: intent, preferredTiers: tiers)
    }
    func isProtectedSurface(bundleID: String, role: String?, subrole: String?, windowTitle: String?) -> Bool { false }
    func supportedBundleIDs() -> [String] { ["com.apple.Notes"] }
}

final class MockTime: Sendable {
    private struct State { var now = 1000.0, last = 980.0 }
    private let state = Mutex(State())
    var now: Double { state.withLock { $0.now } }
    func advance(_ seconds: Double) { state.withLock { $0.now += seconds } }
    func human() { state.withLock { $0.last = $0.now } }
    var sample: ActivitySample { state.withLock { ActivitySample(idle: $0.now - $0.last, lastHardwareInput: $0.last) } }
    var clock: InputClock {
        InputClock(
            now: { self.now }, activity: { self.sample },
            sleep: {
                self.advance($0)
                await Task.yield()
            })
    }
}

@MainActor final class MockDesktopInputDriver: DesktopInputDriverProtocol {
    let target: InputTarget
    var tier: DispatchTier = .accessibility, acceptedTiers: Set<DispatchTier>? = nil, wrote: [DispatchTier] = [], prepared: [DispatchTier] = []
    var selectedText = true, lie = false, timeout = false, documentChanged = false
    var source = "A😀Z", caret = NSRange(location: 1, length: 2), routes: [TextWriteRoute] = []
    var wrongWindow = false, secure = false, locked = false, changeAfterFirst = false, activations = 0
    var afterActivation: (() -> Void)?, afterWrite: (() -> Void)?, afterSample: (() -> Void)?
    var samples: [VerificationSample] = [], sampled = 0, signals = 0, signalValue: Bool? = false
    var managementReads = 0, managementWrites = 0, lastOperation = ""
    var textEntryRefs: Set<String> = []
    var customPrepare: (@MainActor (InputAction, DispatchTier, @escaping PreparedInput.Check) -> PreparedInput?)?
    init(bundle: String = "com.apple.Notes") {
        target = .init(
            handle: "win", generation: 33, process: .init(pid: 5, startTimeMicros: 32, bundleID: bundle), windowID: 17)
    }
    func sessionCheck(context: SessionContext) throws { if locked { throw failure(.sessionLocked) } }
    func resolve(receipt: String, context: SessionContext) throws -> InputBinding {
        guard receipt == "observed", context.clientID == "client" else { throw failure(.staleRef) }
        return .init(target: target, receipt: receipt)
    }
    func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws {
        try sessionCheck(context: context)
        if wrongWindow { throw failure(.wrongWindowFocused) }
        if secure { throw failure(.secureTextField) }
        if documentChanged || action.ref == "stale" { throw failure(.staleRef) }
    }
    func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext) throws
        -> PreparedInput?
    {
        prepared.append(tier)
        let check: PreparedInput.Check = { try self.validate(action, binding: binding, context: context) }
        if let customPrepare {
            return customPrepare(action, tier, check)
        }
        if let acceptedTiers {
            guard acceptedTiers.contains(tier) else { return nil }
        } else {
            guard self.tier == tier else { return nil }
        }
        if action.intent == .type && tier == .accessibility {
            let replaceAll = action.fields["mode"]?.stringValue == "replace"
            guard
                let route = TextWriteRoute.choose(
                    selectedSettable: selectedText,
                    wholeSelection: caret == NSRange(location: 0, length: source.utf16.count), replaceAll: replaceAll,
                    plainValueAvailable: true, notes: target.process?.bundleID == "com.apple.Notes")
            else { return nil }
            let insertion = try action.fields.string("text", empty: true)
            let splice = try TextSplice.edit(
                source: source, selected: caret, replaceAll: replaceAll, insertion: insertion)
            return route.plan(check: check, splice: splice, insertion: insertion) { method, text in
                self.wrote.append(tier)
                self.routes.append(method)
                if self.timeout { throw failure(.timeout) }
                if !self.lie {
                    self.source =
                        method == .plainValue
                        ? text : (self.source as NSString).replacingCharacters(in: self.caret, with: text)
                    self.caret = splice.caret
                }
                self.afterWrite?()
            } readback: {
                try check()
                return (self.source, self.caret)
            }
        }
        return .init(check: check) { fence in
            if tier == .controlledForeground {
                self.activations += 1
                self.afterActivation?()
                try fence.check()
                try check()
            }
            self.wrote.append(tier)
            if self.timeout { throw failure(.timeout) }
            if self.changeAfterFirst { self.wrongWindow = true }
            return InputEffect(
                !self.lie, interference: tier == .controlledForeground ? .expectedForeground : .noneObserved)
        }
    }
    func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget { target }
    func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue {
        managementReads += 1
        return .string("mock")
    }
    func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws -> PreparedInput
    {
        .init(check: { try self.sessionCheck(context: context) }) { _ in
            self.managementWrites += 1
            self.lastOperation = args["op"]?.stringValue ?? ""
            return InputEffect(true)
        }
    }
    func sample(window: String, expect: InputArguments, context: SessionContext) -> VerificationSample {
        sampled += 1
        afterSample?()
        return samples.isEmpty ? .unknown : samples.removeFirst()
    }
    func signal(until: InputArguments, context: SessionContext) -> Bool? {
        signals += 1
        return signalValue
    }
    func isTextEntryRef(_ ref: String, binding: InputBinding, context: SessionContext) -> Bool {
        textEntryRefs.contains(ref)
    }
}

@MainActor struct Fixture {
    let driver: MockDesktopInputDriver, time: MockTime, service: DesktopInputService, leases: ForegroundLeaseManager
    init(
        bundle: String = "com.apple.Notes", tiers: [DispatchTier] = [.accessibility, .pidQuartz, .controlledForeground],
        implicitForeground: Bool = false, axEnabler: ProcessAXEnabler = .shared
    ) {
        let driver = MockDesktopInputDriver(bundle: bundle)
        let time = MockTime()
        let leases = ForegroundLeaseManager(allowImplicitForeground: implicitForeground, probe: { time.sample })
        self.driver = driver
        self.time = time
        self.leases = leases
        service = DesktopInputService(
            driver: driver, router: MockRouter(tiers: tiers), ledger: RequestLedger(), leases: leases,
            allowImplicitForeground: implicitForeground, clock: time.clock, axEnabler: axEnabler
        )
    }
    func context(foreground: Bool = true, clipboard: Bool = false, lane: String = "desktop") -> SessionContext {
        .init(
            clientID: "client", laneID: lane, laneKind: .desktop, allowForeground: foreground, allowClipboard: clipboard
        )
    }
    func args(_ step: JSONValue = .object(["op": .string("type"), "text": .string("é!")]), id: String = "request")
        -> InputArguments
    {
        ["requestID": .string(id), "receipt": .string("observed"), "steps": step]
    }
    let press: JSONValue = .object(["op": .string("press"), "chord": .string("left")])
    func grant(_ args: InputArguments, tool: String = "act", context ctx: SessionContext? = nil) async throws -> String
    {
        try await leases.issueGrant(
            context: ctx ?? context(), target: driver.target,
            intentDigest: InputDigest.intent(tool: tool, arguments: args))
    }
    func act(_ args: InputArguments, _ ctx: SessionContext? = nil) async -> JSONValue? {
        await service.executeAct(arguments: args, context: ctx ?? context()).structuredContent
    }
    func manage(_ args: InputArguments, _ ctx: SessionContext? = nil) async -> JSONValue? {
        await service.executeManage(arguments: args, context: ctx ?? context()).structuredContent
    }
}
