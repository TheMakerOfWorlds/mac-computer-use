import Foundation
import MCLContracts
import MCLDesktopObserve

public struct InputClock: Sendable {
    public let now: @Sendable () -> TimeInterval, activity: @Sendable () -> ActivitySample
    public let sleep: @Sendable (TimeInterval) async throws -> Void
    public init(
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        activity: @escaping @Sendable () -> ActivitySample = ActivitySample.live,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.now = now
        self.activity = activity
        self.sleep = sleep
    }
}

public actor DesktopInputService: DesktopInputProtocol {
    let driver: any DesktopInputDriverProtocol, router: any AppRouterProtocol, clock: InputClock
    let ledger: RequestLedger, leases: ForegroundLeaseManager, allowImplicitForeground: Bool
    let axEnabler: ProcessAXEnabler
    struct EvidenceKey: Hashable {
        let scope: InputScope
        let window: String
    }
    var evidenceRevisions: [EvidenceKey: UUID] = [:]
    var uncertainReceipts = Set<EvidenceKey>()
    struct Wait {
        let scope: InputScope, until: InputArguments, start: Double, deadline: Double
        var interacted: Bool
    }
    var waits: [String: Wait] = [:]

    public init(
        driver: any DesktopInputDriverProtocol, router: any AppRouterProtocol, ledger: RequestLedger,
        leases: ForegroundLeaseManager? = nil, allowImplicitForeground: Bool = true, clock: InputClock = .init(),
        axEnabler: ProcessAXEnabler = .shared
    ) {
        self.driver = driver
        self.router = router
        self.ledger = ledger
        self.leases = leases ?? ForegroundLeaseManager(allowImplicitForeground: allowImplicitForeground)
        self.allowImplicitForeground = allowImplicitForeground
        self.clock = clock
        self.axEnabler = axEnabler
    }

    public func recordIncompleteObservation(window: String, context: SessionContext) {
        evidenceRevisions[EvidenceKey(scope: InputScope(context), window: window)] = UUID()
    }

    func key(_ args: InputArguments, context: SessionContext) throws -> RequestLedger.Key {
        .init(clientID: context.clientID, requestID: args["requestID"] == nil ? UUID().uuidString : try args.string("requestID"))
    }
    func journalDigest(_ args: InputArguments, _ tool: String, _ context: SessionContext) throws -> String {
        try InputDigest.hash(
            .object([
                "tool": .string(tool), "args": .object(args), "lane": .string(context.laneID),
                "epoch": .string(String(context.generation)), "kind": .string(context.laneKind.rawValue),
                "clipboard": .bool(context.allowClipboard), "foreground": .bool(context.allowForeground),
            ]))
    }
    func result(_ receipt: ActionBatchReceipt) throws -> MCPCallResult {
        let value = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(receipt))
        var object = value.objectValue ?? [:]
        let done = receipt.steps.filter { $0.outcome == .verifiedEffect }.count
        let failed = receipt.overallOutcome != .verifiedEffect
        var summary = failed ? receipt.overallOutcome.rawValue : "ok \(done)"
        if failed || receipt.skippedCount > 0 {
            object["done"] = .int(Int64(done))
            if failed {
                summary += " done=\(done)"
                if let reason = receipt.steps.last?.reason, !reason.isEmpty {
                    summary += " reason=\(reason)"
                }
                if let cause = receipt.steps.last?.cause { object["cause"] = .string(cause); summary += " cause=\(cause)" }
                if let candidates = receipt.steps.last?.details?["candidates"]?.arrayValue { summary += " candidates=" + candidates.compactMap(\.stringValue).joined(separator: ",") }
            }
        }
        if receipt.skippedCount > 0 {
            object["skipped"] = .int(Int64(receipt.skippedCount))
            summary += " skipped=\(receipt.skippedCount)"
        }
        if let reason = receipt.steps.last?.reason, reason == "process_started_no_window" || reason.hasPrefix("window=") {
            object["reason"] = .string(reason)
            if reason.hasPrefix("window=") { object["window"] = .string(String(reason.dropFirst(7))) }
            summary += " \(reason)"
        }
        if receipt.recommendedNext != "none" { summary += " next=\(receipt.recommendedNext)" }
        return .text(summary, isError: failed, structured: .object(object))
    }
    func errorResult(_ error: any Error) -> MCPCallResult {
        let issue = error as? MCLError ?? failure(error is CancellationError ? .cancelled : .internalError)
        let result = MCPCallResult.error(issue)
        guard issue.message == issue.code.rawValue, issue.nextHint == nil else { return result }
        return .text("err \(issue.code.rawValue)", isError: true, structured: result.structuredContent)
    }
    func receipt(_ key: RequestLedger.Key, window: String, base: String, steps: [StepOutcome], count: Int)
        -> ActionBatchReceipt
    {
        let outcome = steps.last?.outcome ?? .refusedBeforeDispatch
        return .init(
            requestID: key.requestID, targetHandle: window, baseReceipt: base, overallOutcome: outcome, steps: steps,
            skippedCount: count - steps.filter { $0.outcome != .refusedBeforeDispatch }.count,
            recommendedNext: outcome == .verifiedEffect ? "none" : "observe")
    }

    public static func formatReadSummary(op: String, value: JSONValue) -> String {
        func quoted(_ value: String?) -> String {
            guard let value, !value.isEmpty, let data = try? JSONEncoder().encode(value) else { return "" }
            return " " + String(decoding: data, as: UTF8.self)
        }
        switch op {
        case "app.list":
            guard let items = value.arrayValue else { return op }
            if items.isEmpty { return "(no apps)" }
            let counts = Dictionary(items.compactMap { $0["bundleId"]?.stringValue }.map { ($0, 1) }, uniquingKeysWith: +)
            return items.compactMap { item in
                guard let app = item["app"]?.stringValue, let bundle = item["bundleId"]?.stringValue else { return nil }
                let name = quoted(item["name"]?.stringValue)
                return (item["instances"]?.intValue ?? counts[bundle]) == 1 ? "\(bundle)\(name)" : "\(app) \(bundle)\(name)"
            }.joined(separator: "\n")
        case "window.list":
            guard let items = value.arrayValue else { return op }
            if items.isEmpty { return "(no windows)" }
            return items.compactMap { item in
                guard let win = item["window"]?.stringValue, let bundle = item["bundleId"]?.stringValue else { return nil }
                let state = item["minimized"]?.boolValue == true ? "min" : (item["onScreen"]?.boolValue == true ? "on" : "off")
                let bounds = item["bounds"]?.arrayValue?.compactMap(\.intValue) ?? []
                let box = bounds.count == 4 ? " (\(bounds[0]),\(bounds[1]),\(bounds[2]),\(bounds[3]))" : ""
                let title = quoted(item["title"]?.stringValue)
                return "\(win) \(bundle) \(state)\(box)\(title)"
            }.joined(separator: "\n")
        case "space.list":
            guard let items = value.arrayValue else { return op }
            let grouped = Dictionary(grouping: items.compactMap { item -> (Int, String, Bool)? in
                guard let space = item["space"]?.stringValue else { return nil }
                return (item["display"]?.intValue ?? 0, space, item["current"]?.boolValue == true)
            }, by: { $0.0 })
            return grouped.keys.sorted().map { display in
                grouped[display, default: []].map { $0.2 ? "\($0.1)*" : $0.1 }.joined(separator: " ")
            }.joined(separator: " | ")
        case "clipboard.read":
            return value.stringValue ?? "(empty)"
        default:
            if let data = try? JSONEncoder().encode(value), let text = String(data: data, encoding: .utf8), !text.isEmpty {
                return text
            }
            return op
        }
    }

    public func executeAct(arguments args: InputArguments, context: SessionContext) async -> MCPCallResult {
        do {
            let args = try DesktopArgumentNormalizer.normalize(tool: "act", arguments: args)
            try args.keysOnly("requestID", "receipt", "window", "steps", "foregroundGrant", "foreground")
            let requestedReceipt = try args["receipt"].map { _ in try args.string("receipt") }
            let requestedWindow = try args["window"].map { _ in try args.string("window") }
            guard (requestedReceipt != nil) != (requestedWindow != nil) else { throw failure(.invalidRequest) }
            guard let raw = args["steps"] else { throw failure(.invalidRequest) }
            let list = raw.arrayValue ?? [raw]
            guard (1...MCLConstants.maxBatchSteps).contains(list.count) else { throw failure(.invalidRequest) }
            let steps = try list.map(InputAction.init)
            let token = args["foregroundGrant"] == nil ? nil : try args.string("foregroundGrant")
            let forceForeground: Bool
            if let rawForeground = args["foreground"] {
                guard case .bool(let flag) = rawForeground else { throw failure(.invalidRequest) }
                forceForeground = flag
            } else {
                forceForeground = false
            }
            let digest = try InputDigest.intent(tool: "act", arguments: args)
            let requestKey = try key(args, context: context)
            switch try await ledger.admit(requestKey, digest: journalDigest(args, "act", context)) {
            case .replay(let saved): return try result(saved)
            case .fresh: break
            }
            var outcomes: [StepOutcome] = []
            var window = ""
            var base = requestedReceipt ?? ""
            var lease: ForegroundLeaseManager.Lease?
            var exclusiveLease = false
            do {
                guard (token == nil && !forceForeground) || context.allowForeground else { throw failure(.foregroundDisallowed) }
                if let requestedWindow {
                    let binding = try await driver.resolve(window: requestedWindow, steps: steps, context: context)
                    base = binding.receipt
                }
                guard !uncertainReceipts.contains(EvidenceKey(scope: InputScope(context), window: base)) else {
                    throw failure(.staleRef, "receipt_uncertain")
                }
                try await driver.sessionCheck(context: context)
                let binding = try await driver.resolve(receipt: base, context: context)
                window = binding.target.handle
                if let process = binding.target.process {
                    axEnabler.ensureEnabled(process: process)
                }
                if !binding.complete { recordIncompleteObservation(window: window, context: context) }
                guard let bundle = binding.target.process?.bundleID,
                    !router.isProtectedSurface(bundleID: bundle, role: nil, subrole: nil, windowTitle: nil)
                else { throw failure(.protectedSurface) }
                lease = try await leases.acquire(
                    binding.target, context: context, exclusive: false, digest: digest, token: nil)
                guard !uncertainReceipts.contains(EvidenceKey(scope: InputScope(context), window: base)) else {
                    throw failure(.staleRef, "receipt_uncertain")
                }
                for action in steps { try await driver.validate(action, binding: binding, context: context) }
                var lastClickedTextEntryRef: String?
                for (index, rawAction) in steps.enumerated() {
                    try Task.checkCancellation()
                    var action = rawAction
                    if action.intent == .type, action.ref == nil, let expectedRef = lastClickedTextEntryRef {
                        action.expectedFocusRef = expectedRef
                    }
                    try await driver.validate(action, binding: binding, context: context)
                    let route = router.route(bundleID: bundle, intent: action.intent)
                    guard route.bundleID == bundle, route.intent == action.intent else { throw failure(.unauthorized) }
                    var selected: (DispatchTier, PreparedInput)?
                    if !forceForeground {
                        for tier in Set(route.preferredTiers.map(\.rawValue)).sorted().compactMap(
                            DispatchTier.init(rawValue:)) where tier != .controlledForeground
                        {
                            if let plan = try await driver.prepare(action, tier: tier, binding: binding, context: context) {
                                selected = (tier, plan)
                                break
                            }
                        }
                    }
                    if selected == nil, route.preferredTiers.contains(.controlledForeground) {
                        guard context.allowForeground else { throw failure(.foregroundDisallowed) }
                        if !exclusiveLease {
                            if let old = lease {
                                await leases.release(old)
                                lease = nil
                            }
                            lease = try await leases.acquire(
                                binding.target, context: context, exclusive: true, digest: digest, token: token,
                                allowImplicit: forceForeground)
                            exclusiveLease = true
                        }
                        try await driver.validate(action, binding: binding, context: context)
                        if let plan = try await driver.prepare(
                            action, tier: .controlledForeground, binding: binding, context: context)
                        {
                            selected = (.controlledForeground, plan)
                        }
                    }
                    guard let (tier, plan) = selected, let held = lease else { throw failure(.unsupported) }
                    try await plan.check()
                    try held.fence.check()
                    let pending = StepOutcome(
                        index: index, op: action.intent.rawValue, outcome: .dispatchedUnverified, tier: tier,
                        reason: "journal_recovery", interference: .unknown)
                    try await ledger.markPossible(
                        requestKey,
                        pending: receipt(
                            requestKey, window: window, base: base, steps: outcomes + [pending], count: steps.count))
                    var step = await plan.dispatch(held.fence, index: index, op: action.intent.rawValue, tier: tier)
                    let shouldEscalate = !forceForeground
                        && tier != .controlledForeground
                        && step.outcome == .dispatchedUnverified
                        && step.interference != .interferenceDetected
                        && route.preferredTiers.contains(.controlledForeground)
                        && context.allowForeground
                        && ((action.intent == .click && step.reason == "focus_elsewhere")
                            || (action.intent == .type && action.ref != nil && step.reason == "focus_elsewhere")
                            || (action.intent == .setValue && step.reason == "value_unchanged"))
                    if shouldEscalate {
                        if !exclusiveLease {
                            if let old = lease {
                                await leases.release(old)
                                lease = nil
                            }
                            if let acquired = try? await leases.acquire(
                                binding.target, context: context, exclusive: true, digest: digest, token: token,
                                allowImplicit: false)
                            {
                                lease = acquired
                                exclusiveLease = true
                            }
                        }
                        if exclusiveLease, let fgLease = lease {
                            try await driver.validate(action, binding: binding, context: context)
                            if let fgPlan = try await driver.prepare(
                                action, tier: .controlledForeground, binding: binding, context: context)
                            {
                                try await fgPlan.check()
                                try fgLease.fence.check()
                                step = await fgPlan.dispatch(
                                    fgLease.fence, index: index, op: action.intent.rawValue, tier: .controlledForeground)
                            }
                        }
                    }
                    outcomes.append(step)
                    if step.outcome != .verifiedEffect || step.interference == .interferenceDetected { break }
                    if action.intent == .click, let ref = action.ref,
                       await driver.isTextEntryRef(ref, binding: binding, context: context)
                    {
                        lastClickedTextEntryRef = ref
                    } else if [.click, .press, .menu].contains(action.intent) {
                        lastClickedTextEntryRef = nil
                    }
                }
            } catch {
                let index = outcomes.count
                outcomes.append(
                    .init(
                        index: index, op: steps[index].intent.rawValue, outcome: .refusedBeforeDispatch,
                        reason: inputReason(error), cause: inputCause(error), details: (error as? MCLError)?.details))
            }
            if outcomes.last?.outcome == .dispatchedUnverified {
                recordIncompleteObservation(window: window, context: context)
                uncertainReceipts.insert(EvidenceKey(scope: InputScope(context), window: base))
            }
            if let lease { await leases.release(lease) }
            let saved = receipt(requestKey, window: window, base: base, steps: outcomes, count: steps.count)
            try await ledger.finish(requestKey, receipt: saved)
            return try result(saved)
        } catch { return errorResult(error) }
    }

    public func executeManage(arguments args: InputArguments, context: SessionContext) async -> MCPCallResult {
        do {
            let args = try DesktopArgumentNormalizer.normalize(tool: "manage", arguments: args)
            if let all = args["all"], all.boolValue == nil { throw failure(.invalidRequest) }
            let op = try args.string("op")
            let reads = ["app.list", "window.list", "window.geometry", "space.list", "clipboard.read"]
            let fields = args.filter { $0.key != "requestID" }
            switch op {
            case "app.list": try fields.keysOnly("op", "all")
            case "space.list", "clipboard.read": try fields.keysOnly("op")
            case "window.list":
                try fields.keysOnly("op", "app", "all")
                if fields["app"] != nil { _ = try fields.string("app") }
            case "app.launch", "app.quit":
                try fields.keysOnly("op", "app")
                _ = try fields.string("app")
            case "window.close", "window.minimize", "window.restore", "window.zoom":
                try fields.keysOnly("op", "window")
                _ = try fields.string("window")
            case "window.place":
                try fields.keysOnly("op", "window", "space")
                _ = try fields.string("window")
                _ = try fields.string("space")
            case "window.geometry":
                try fields.keysOnly("op", "window", "geometry")
                _ = try fields.string("window")
                if let raw = fields["geometry"] {
                    guard let geo = raw.objectValue, !geo.isEmpty else { throw failure(.invalidRequest) }
                    try geo.keysOnly("x", "y", "width", "height")
                    for field in geo.keys {
                        _ = try geo.integer(
                            field, range: (["width", "height"].contains(field) ? 1 : Int(Int32.min))...Int(Int32.max),
                            default: 0)
                    }
                }
            case "window.focus":
                try fields.keysOnly("op", "window", "foregroundGrant")
                _ = try fields.string("window")
            case "clipboard.write":
                try fields.keysOnly("op", "text", "foregroundGrant")
                _ = try fields.string("text", empty: true, max: 1_048_576)
            default: throw failure(.invalidRequest)
            }
            if op.hasPrefix("clipboard.") {
                guard context.allowClipboard else { throw failure(.permissionDenied) }
            }
            if reads.contains(op) && (op != "window.geometry" || fields["geometry"] == nil) {
                try await driver.sessionCheck(context: context)
                let value = try await driver.readManagement(fields, context: context)
                try await driver.sessionCheck(context: context)
                let summary = Self.formatReadSummary(op: op, value: value)
                return .text(summary, structured: .object(["result": value]))
            }
            let exclusive = op == "window.focus"
            if exclusive && !context.allowForeground { throw failure(.foregroundDisallowed) }
            let token = fields["foregroundGrant"] == nil ? nil : try fields.string("foregroundGrant")
            if exclusive && token == nil && !allowImplicitForeground { throw failure(.needsForeground) }
            let digest = try InputDigest.intent(tool: "manage", arguments: args)
            let key = try key(args, context: context)
            switch try await ledger.admit(key, digest: journalDigest(args, "manage", context)) {
            case .replay(let saved): return try result(saved)
            case .fresh: break
            }
            let step: StepOutcome
            var handle = ""
            var lease: ForegroundLeaseManager.Lease?
            do {
                try await driver.sessionCheck(context: context)
                let target = try await driver.manageTarget(fields, context: context)
                handle = target.handle
                let held = try await leases.acquire(
                    target, context: context, exclusive: exclusive || (op == "app.launch" && context.allowForeground), digest: digest, token: token)
                lease = held
                let plan = try await driver.prepareManagement(fields, target: target, context: context)
                try await plan.check()
                try held.fence.check()
                let tier: DispatchTier =
                    exclusive ? .controlledForeground : (op.hasPrefix("app.") ? .documentCommand : .accessibility)
                let pending = StepOutcome(
                    index: 0, op: op, outcome: .dispatchedUnverified, tier: tier, reason: "journal_recovery",
                    interference: .unknown)
                try await ledger.markPossible(
                    key, pending: receipt(key, window: handle, base: "", steps: [pending], count: 1))
                step = await plan.dispatch(held.fence, index: 0, op: op, tier: tier)
            } catch { step = .init(index: 0, op: op, outcome: .refusedBeforeDispatch, reason: inputReason(error), cause: inputCause(error), details: (error as? MCLError)?.details) }
            if let lease { await leases.release(lease) }
            if step.outcome == .dispatchedUnverified { recordIncompleteObservation(window: handle, context: context) }
            let saved = receipt(key, window: handle, base: "", steps: [step], count: 1)
            try await ledger.finish(key, receipt: saved)
            return try result(saved)
        } catch { return errorResult(error) }
    }
}
