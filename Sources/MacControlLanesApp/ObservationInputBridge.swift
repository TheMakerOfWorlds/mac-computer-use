#if MCL_INTEGRATED_TRANSPORTS
import ApplicationServices
import Foundation
import MCLContracts
import MCLDesktopInput
import MCLDesktopObserve

@MainActor protocol ObservationRegisteringDriver: DesktopInputDriverProtocol {
    func scopedAppProcess(_ app: String, context: SessionContext) throws -> ProcessIdentity?
    func registerObservation(receipt: String, observation: NativeInputObservation, context: SessionContext) throws
    func registerListedWindows(_ descriptors: [WindowDescriptor], context: SessionContext) throws
}
extension LiveMacOSInputDriver: ObservationRegisteringDriver {}
extension ObservationRegisteringDriver {
    func scopedAppProcess(_ app: String, context: SessionContext) throws -> ProcessIdentity? { nil }
    func registerListedWindows(_ descriptors: [WindowDescriptor], context: SessionContext) throws {}
}

@MainActor final class ObservationInputBridge: DesktopInputDriverProtocol {
    private let makeDriver: () -> any ObservationRegisteringDriver, live: any ObservationRegisteringDriver
    private let focusedElement: (Int32, AXUIElement) throws -> AXUIElement
    private struct Target {
        let evidence: ObservationEvidence, window: AXUIElement, responder: AXUIElement, focusedRef: String?
        var observation: NativeInputObservation?
    }
    private var targets: [String: Target] = [:]
    private var targetOrder: [String] = []
    private var currentReceipt: String?
    var acquireObservation: ((String, SessionContext) async throws -> String)?
    func bindLaunches(to observer: DesktopObserverService) {
        (live as? LiveMacOSInputDriver)?.launchedWindow = { [weak self] process, context in
            let rows = try await observer.listWindows(appBundleID: process.bundleID).filter { $0.process == process && $0.isOnScreen && !$0.isMinimized && !$0.isShelved }
            guard let self else { throw MCLError(code: .staleRef, message: "session_retired") }
            try self.registerListedWindows(rows, context: context)
            return rows.first?.handle
        }
    }
    private var actionDrivers: [String: (refs: String, driver: any ObservationRegisteringDriver)] = [:]
    private var listedWindows: [InputScope: [String: WindowDescriptor]] = [:]
    private var stale: MCLError { MCLError(code: .staleRef, message: "No current, exact input evidence.") }

    convenience init(router: any AppRouterProtocol) {
        self.init(makeDriver: { LiveMacOSInputDriver(router: router) }, focusedElement: Self.focusedResponder)
    }

    init(makeDriver: @escaping () -> any ObservationRegisteringDriver, focusedElement: @escaping (Int32, AXUIElement) throws -> AXUIElement) {
        self.makeDriver = makeDriver; live = makeDriver(); self.focusedElement = focusedElement
    }

    private static func focusedResponder(pid: Int32, window: AXUIElement) throws -> AXUIElement {
        ProcessAXEnabler.shared.ensureEnabled(pid: pid)
        let app = AXUIElementCreateApplication(pid)
        func element(_ owner: AXUIElement, _ attribute: String) throws -> AXUIElement {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(owner, attribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw MCLError(code: .wrongElementFocused, message: "No verified focused responder.") }
            return raw as! AXUIElement
        }
        guard AXUIElementSetMessagingTimeout(app, 0.25) == .success,
              try CFEqual(element(app, kAXFocusedWindowAttribute), window) else { throw MCLError(code: .wrongWindowFocused, message: "Observed window is not the app's focused window.") }
        let responder = try element(app, kAXFocusedUIElementAttribute)
        guard CFEqual(responder, window) || (try? element(responder, kAXWindowAttribute)) == window else { throw MCLError(code: .wrongElementFocused, message: "Focused responder belongs to another window.") }
        return responder
    }

    func register(_ evidence: ObservationEvidence, context: SessionContext) throws {
        guard [.window, .dialog, .menu].contains(evidence.surface),
            let root = evidence.nodes.first(where: { $0.parentRef == nil }) else { throw stale }
        let surfaceRoot = try evidence.resolveNativeElement(receipt: evidence.receipt, ref: root.ref, context: context)
        let window: AXUIElement
        if evidence.surface == .dialog, let raw = Self.read(surfaceRoot, kAXWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID(), LiveMacOSInputDriver.windowID(raw as! AXUIElement) == evidence.window.windowID { window = raw as! AXUIElement }
        else { window = surfaceRoot }
        let responder = (try? focusedElement(evidence.window.process.pid, window)) ?? window
        let editable = evidence.nodes.filter { $0.enabled && ["AXTextArea", "AXTextField", "AXSecureTextField", "AXSearchField", "AXComboBox"].contains($0.role) }
        let candidates = editable.count == 1 ? editable : editable.filter(\.focused)
        let focusedRef = candidates.first { node in
            guard let element = try? evidence.resolveNativeElement(receipt: evidence.receipt, ref: node.ref, context: context) else { return false }
            return CFEqual(element, responder)
        }?.ref
        var bound = Target(evidence: evidence, window: window, responder: responder, focusedRef: focusedRef, observation: nil)
        bound.observation = try install(bound, refs: [], context: context, on: live)
        if targets.updateValue(bound, forKey: evidence.receipt) != nil {
            targetOrder.removeAll { $0 == evidence.receipt }
        }
        targetOrder.append(evidence.receipt)
        while targetOrder.count > 16 {
            let old = targetOrder.removeFirst()
            targets.removeValue(forKey: old)
            actionDrivers.removeValue(forKey: old)
        }
        currentReceipt = evidence.receipt
    }

    @discardableResult
    private func install(_ target: Target, refs: [String], context: SessionContext, on driver: any ObservationRegisteringDriver) throws -> NativeInputObservation {
        let evidence = target.evidence
        let elements = try Dictionary(uniqueKeysWithValues: refs.map { ref in
            (ref, try evidence.resolveNativeElement(receipt: evidence.receipt, ref: ref, context: context))
        })
        let observation = NativeInputObservation(descriptor: evidence.window, window: target.window, responder: target.responder, elements: elements,
            expires: evidence.expires, complete: evidence.complete,
            imageGeometry: evidence.imageGeometry.map {
                InputImageGeometry(width: $0.width, height: $0.height, crop: $0.cropOrigin, imageID: $0.imageID)
            }, isMenu: evidence.surface == .menu, scopeRoot: evidence.surface == .dialog ? try evidence.nodes.first(where: { $0.parentRef == nil }).map { try evidence.resolveNativeElement(receipt: evidence.receipt, ref: $0.ref, context: context) } : nil,
            opaquePrivacy: { try evidence.checkPrivacyForOpaqueHit() },
            fresh: { evidence.isCurrent(context: context) }, point: { token in
                guard let ref = token.stringValue, let element = elements[ref] else { return nil }
                var position = CGPoint.zero, size = CGSize.zero
                guard let rawPosition = Self.read(element, kAXPositionAttribute),
                    let rawSize = Self.read(element, kAXSizeAttribute),
                    CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID(),
                    AXValueGetType(rawPosition as! AXValue) == .cgPoint,
                    AXValueGetType(rawSize as! AXValue) == .cgSize,
                    AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
                    AXValueGetValue(rawSize as! AXValue, .cgSize, &size),
                    position.x.isFinite, position.y.isFinite, size.width > 0, size.height > 0
                else { return nil }
                return CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
            }, qualified: { action, tier in
                guard evidence.isCurrent(context: context) else { return false }
                let refs = Self.actionRefs(action)
                guard refs.allSatisfy({ ref in
                    guard let element = elements[ref],
                        let current = try? evidence.resolveLiveAXElement(receipt: evidence.receipt, ref: ref, context: context)
                    else { return false }
                    return CFEqual(element, current)
                }) else { return false }
                let primaryRef = action.fields["ref"]?.stringValue ?? refs.first
                let resolved = primaryRef.flatMap { elements[$0] }
                switch tier {
                case .accessibility:
                    if let resolved { return action.intent == .menu || action.intent != .type || resolved == target.responder || ["AXTextArea", "AXTextField", "AXSecureTextField", "AXSearchField", "AXComboBox"].contains(Self.read(resolved, kAXRoleAttribute) as? String ?? "") }
                    return action.intent == .menu || (action.intent == .type && (target.focusedRef.flatMap { elements[$0] } == target.responder || ["AXTextArea", "AXTextField", "AXSecureTextField", "AXSearchField", "AXComboBox"].contains(Self.read(target.responder, kAXRoleAttribute) as? String ?? "")))
                case .controlledForeground:
                    return [.press, .type, .click, .scroll, .drag, .hover, .setValue].contains(action.intent)
                case .pidQuartz:
                    return [.click, .scroll, .drag, .hover].contains(action.intent)
                case .documentCommand:
                    return [.type, .setValue, .selectText].contains(action.intent)
                }
            }, witness: { _ in evidence.isCurrent(context: context) })
        try driver.registerObservation(receipt: evidence.receipt, observation: observation, context: context)
        return observation
    }

    func cursorPoints(for action: InputAction, receipt: String? = nil, window: String? = nil, context: SessionContext) -> (primary: CGPoint?, secondary: CGPoint?) {
        guard let receipt = receipt ?? window.flatMap({ latestReceipt(for: $0, context: context) }) ?? (window == nil ? currentReceipt : nil), let target = targets[receipt], target.evidence.isCurrent(context: context) else { return (nil, nil) }
        func point(_ token: JSONValue?) -> CGPoint? {
            guard let token else { return nil }
            if token.arrayValue != nil || token.objectValue != nil || DesktopPointToken.numericString(token) != nil { return target.observation?.point(for: token) }
            guard let ref = token.stringValue, target.evidence.deliveredRefs.contains(ref),
                  let element = try? target.evidence.resolveLiveAXElement(receipt: target.evidence.receipt, ref: ref, context: context)
            else { return nil }
            return Self.center(of: element)
        }
        let fallback = Self.center(of: target.window) ?? Self.center(of: target.evidence.window.bounds)
        switch action.intent {
        case .click, .scroll, .hover:
            return (point(action.fields["at"]) ?? fallback, nil)
        case .drag:
            return (point(action.fields["from"]) ?? fallback, point(action.fields["to"]) ?? fallback)
        case .type:
            return (point(action.fields["ref"]) ?? Self.center(of: target.responder) ?? fallback, nil)
        case .press:
            return (Self.center(of: target.responder) ?? fallback, nil)
        case .setValue, .selectText, .ax:
            return (point(action.fields["ref"]) ?? fallback, nil)
        case .menu, .launch, .observe:
            return (fallback, nil)
        }
    }

    func cursorPointForWindow(_ handle: String, context: SessionContext) -> CGPoint? {
        if let receipt = currentReceipt, let target = targets[receipt], target.evidence.isCurrent(context: context), target.evidence.window.handle == handle {
            return Self.center(of: target.evidence.window.bounds)
        }
        return listedWindows[InputScope(context)]?[handle].flatMap { Self.center(of: $0.bounds) }
    }

    func cursorPointForManagement(_ args: InputArguments, context: SessionContext) -> CGPoint? {
        guard let handle = args["window"]?.stringValue else { return nil }
        return cursorPointForWindow(handle, context: context)
    }

    private static func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func center(of element: AXUIElement) -> CGPoint? {
        guard let rawPosition = read(element, kAXPositionAttribute),
              let rawSize = read(element, kAXSizeAttribute),
              CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID(),
              AXValueGetType(rawPosition as! AXValue) == .cgPoint,
              AXValueGetType(rawSize as! AXValue) == .cgSize
        else { return nil }
        var position = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
              AXValueGetValue(rawSize as! AXValue, .cgSize, &size),
              position.x.isFinite, position.y.isFinite, size.width > 0, size.height > 0
        else { return nil }
        return CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
    }

    private static func center(of rect: RectValue) -> CGPoint? {
        guard [rect.x, rect.y, rect.width, rect.height].allSatisfy(\.isFinite), rect.width > 0, rect.height > 0 else { return nil }
        return CGPoint(x: rect.x + rect.width / 2, y: rect.y + rect.height / 2)
    }

    private func driver(for action: InputAction, binding: InputBinding, context: SessionContext) throws -> any ObservationRegisteringDriver {
        guard let target = targets[binding.receipt] else { throw stale }
        try target.evidence.validate(receipt: binding.receipt, context: context)
        let requested = Self.actionRefs(action)
        guard requested.allSatisfy(target.evidence.deliveredRefs.contains) else { throw stale }
        let refs = requested + (action.intent == .type ? [target.focusedRef].compactMap { $0 } : [])
        let refKey = Array(Set(refs)).sorted().joined(separator: "\u{1f}")
        guard !refKey.isEmpty else { return live }
        if let actionDriver = actionDrivers[binding.receipt], actionDriver.refs == refKey { return actionDriver.driver }
        let driver = makeDriver()
        try install(target, refs: Array(Set(refs)), context: context, on: driver)
        actionDrivers[binding.receipt] = (refKey, driver)
        return driver
    }

    func latestReceipt(for window: String, context: SessionContext) -> String? {
        targetOrder.reversed().first { receipt in
            guard let target = targets[receipt], target.evidence.window.handle == window else { return false }
            return target.evidence.isCurrent(context: context)
        }
    }

    private static func actionRefs(_ action: InputAction) -> [String] {
        Array(Set(action.references)).sorted()
    }

    func sessionCheck(context: SessionContext) throws { try live.sessionCheck(context: context) }
    func resolve(receipt: String, context: SessionContext) throws -> InputBinding {
        guard let target = targets[receipt] else { throw stale }
        try target.evidence.validate(receipt: receipt, context: context)
        return try live.resolve(receipt: receipt, context: context)
    }
    func resolve(window: String, context: SessionContext) throws -> InputBinding {
        guard let receipt = latestReceipt(for: window, context: context) else { throw stale }
        return try live.resolve(receipt: receipt, context: context)
    }
    func resolve(window: String, steps: [InputAction], context: SessionContext) async throws -> InputBinding {
        if let receipt = latestReceipt(for: window, context: context) { return try resolve(receipt: receipt, context: context) }
        guard steps.allSatisfy({ $0.references.isEmpty }), let acquireObservation else { throw stale }
        let receipt = try await acquireObservation(window, context)
        let binding = try resolve(receipt: receipt, context: context)
        guard binding.target.handle == window else { throw stale }
        return binding
    }
    func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws {
        try driver(for: action, binding: binding, context: context).validate(action, binding: binding, context: context)
    }
    func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext) throws -> PreparedInput? {
        try driver(for: action, binding: binding, context: context).prepare(action, tier: tier, binding: binding, context: context)
    }
    func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget { try live.manageTarget(args, context: context) }
    func registerListedWindows(_ descriptors: [WindowDescriptor], context: SessionContext) throws {
        listedWindows[InputScope(context)] = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.handle, $0) })
        try live.registerListedWindows(descriptors, context: context)
    }
    func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue { try live.readManagement(args, context: context) }
    func scopedAppProcess(_ app: String, context: SessionContext) throws -> ProcessIdentity? { try live.scopedAppProcess(app, context: context) }
    func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws -> PreparedInput {
        try live.prepareManagement(args, target: target, context: context)
    }
    func sample(window: String, expect: InputArguments, context: SessionContext) -> VerificationSample { live.sample(window: window, expect: expect, context: context) }
    func signal(until: InputArguments, context: SessionContext) -> Bool? { live.signal(until: until, context: context) }
    func isTextEntryRef(_ ref: String, binding: InputBinding, context: SessionContext) -> Bool {
        guard let target = targets[binding.receipt],
              target.evidence.deliveredRefs.contains(ref),
              let element = try? target.evidence.resolveLiveAXElement(receipt: target.evidence.receipt, ref: ref, context: context)
        else { return false }
        let role = Self.read(element, kAXRoleAttribute) as? String
        let subrole = Self.read(element, kAXSubroleAttribute) as? String
        let editable = Self.read(element, "AXEditable") as? Bool == true
        return LiveMacOSInputDriver.isTextEntryElement(role: role, subrole: subrole, editable: editable)
    }
}
#endif
